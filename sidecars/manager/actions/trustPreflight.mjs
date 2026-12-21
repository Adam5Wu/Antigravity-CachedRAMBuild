import { badRequest, conflictError, validateTrustResolutionParams } from '../config.mjs';
import { PINNED_AIM_RELEASE } from '../installer.mjs';

export function buildAffectedDisksSummary(sys, cfg = null, scan = null, actionName = '') {
  const activeLetter = cfg?.volume?.driveLetter ? String(cfg.volume.driveLetter).toUpperCase() : null;
  const isUninstall = actionName === 'uninstall';
  const disks = Array.isArray(sys?.aimDisks) ? sys.aimDisks : [];
  return disks.map((d) => {
    const driveLetter = String(d.driveLetter || '').toUpperCase();
    const mounted = Boolean(d.mounted);
    const isManaged = Boolean(activeLetter && driveLetter === activeLetter);
    const regSrc = d.registrySource || '';
    const persistentConfig = regSrc === 'prefixed' || regSrc === 'unprefixed';
    const sizeGB = Number(d.sizeGB || 0);
    const label = String(d.label || 'RAMBUILD');
    const usedBytes =
      isManaged && scan && Number.isFinite(Number(scan.usedBytes))
        ? Number(scan.usedBytes)
        : Number.isFinite(Number(d.totalBytes)) && Number.isFinite(Number(d.freeBytes))
          ? Math.max(0, Number(d.totalBytes) - Number(d.freeBytes))
          : 0;

    let impactSummary;
    if (isManaged) {
      if (isUninstall) {
        impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB): will be removed and all files on it will be lost.`;
      } else {
        impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB): builds, caches, and plugin data will be cleared, then remounted.`;
      }
    } else if (persistentConfig) {
      if (isUninstall) {
        impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB, saved in registry): will be unmounted and all files on it will be lost.`;
      } else {
        impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB, saved in registry): files will be lost, then drive remounts empty.`;
      }
    } else {
      impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB, temporary): files and drive letter will be lost (no saved registry setting).`;
    }

    return {
      driveLetter,
      label,
      sizeGB,
      mounted,
      isManaged,
      persistentConfig,
      usedBytes,
      registrySource: regSrc || (mounted ? 'cim-only' : 'unknown'),
      impactSummary,
    };
  });
}

function makeTrustCurrentOption({ label, description, discouraged = false, isDefault = false }) {
  return {
    id: 'trust_current',
    label,
    description,
    submitButtonLabel: discouraged ? 'Trust Anyway' : 'Trust & Continue',
    buttonVariant: discouraged ? 'warn' : isDefault ? 'primary' : 'warn',
    destructive: false,
    discouraged,
    allowUnpinned: false,
  };
}

function makeCleanReinstallPinnedOption({ isDefault = false }) {
  return {
    id: 'clean_reinstall_pinned',
    label: `Clean reinstall v${PINNED_AIM_RELEASE.version} (Recommended)`,
    description: 'Replaces AIM Toolkit using a freshly downloaded verified installer without running local files.',
    submitButtonLabel: `Clean Reinstall v${PINNED_AIM_RELEASE.version}`,
    buttonVariant: 'danger',
    destructive: true,
    discouraged: false,
    allowUnpinned: false,
  };
}

function makeCleanReinstallLatestOption({ latestVersion, isDefault = false }) {
  const verLabel = latestVersion ? `v${latestVersion}` : 'latest release';
  return {
    id: 'clean_reinstall_latest',
    label: `Clean reinstall ${verLabel} (unverified)`,
    description: 'Removes the current AIM Toolkit folder and installs the latest release from SourceForge.',
    submitButtonLabel: `Clean Reinstall ${verLabel}`,
    buttonVariant: 'danger',
    destructive: true,
    discouraged: false,
    allowUnpinned: true,
  };
}

function makeCleanUninstallOption({ isDefault = false, useLatest = false, latestVersion = null }) {
  if (useLatest) {
    const verLabel = latestVersion ? `v${latestVersion}` : 'latest release';
    return {
      id: 'clean_uninstall',
      label: `Clean uninstall using ${verLabel} (unverified)`,
      description: `Downloads ${verLabel} from SourceForge, checks official driver signatures, and removes AIM Toolkit without running local files.`,
      submitButtonLabel: `Clean Uninstall (${verLabel})`,
      buttonVariant: 'danger',
      destructive: true,
      discouraged: false,
      allowUnpinned: true,
    };
  }
  return {
    id: 'clean_uninstall',
    label: 'Clean uninstall (Recommended)',
    description:
      'Uses a freshly downloaded verified copy to remove the driver and AIM Toolkit folder without running local files.',
    submitButtonLabel: 'Clean Uninstall',
    buttonVariant: 'danger',
    destructive: true,
    discouraged: false,
    allowUnpinned: false,
  };
}

export function buildTrustResolutionPlan({
  trust,
  upstreamCheck = null,
  aimLatest = null,
  affectedDisks = [],
  actionName = '',
}) {
  const isUninstall = actionName === 'uninstall';
  const installedVer = trust?.installedVersion || null;
  const pinnedVer = PINNED_AIM_RELEASE.version;
  const latestVer = aimLatest?.version || null;
  const hasDifferentLatest = Boolean(latestVer && latestVer !== pinnedVer);
  const hasMountedDisks = affectedDisks.some((d) => d.mounted);

  const options = [];
  let scenario = 'unrecorded_other';
  let severity = 'warn';
  let headline = '';
  let detail = '';
  let defaultOption = '';
  let diffFiles = Array.isArray(trust?.changedFiles) ? trust.changedFiles : [];

  if (trust?.status === 'signature_invalid') {
    scenario = 'signature_invalid';
    severity = 'error';
    const sigErrs =
      Array.isArray(trust.signatureErrors) && trust.signatureErrors.length > 0
        ? trust.signatureErrors.join('; ')
        : 'Driver signature check failed.';
    headline = `AIM Toolkit failed driver signature verification: ${sigErrs}`;
    detail =
      'Official driver signature checks cannot be skipped. Reinstall or uninstall using a fresh download instead.';
    if (isUninstall) {
      options.push(makeCleanUninstallOption({ isDefault: true }));
      defaultOption = 'clean_uninstall';
    } else {
      options.push(makeCleanReinstallPinnedOption({ isDefault: true }));
      if (hasDifferentLatest) {
        options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer }));
      }
      defaultOption = 'clean_reinstall_pinned';
    }
  } else if (installedVer === pinnedVer) {
    if (upstreamCheck?.pinnedUpstreamChanged === true) {
      scenario = 'pinned_upstream_changed';
      const isUnrecorded = trust?.status === 'unrecorded';
      if (isUnrecorded) {
        severity = 'warn';
        headline = `AIM Toolkit v${pinnedVer} changed on SourceForge and is not yet trusted here.`;
        detail =
          'Our verified copy no longer matches SourceForge. Trust your installed copy or reinstall the latest release.';
        if (Array.isArray(upstreamCheck.changedFilesVsUpstream)) {
          diffFiles = upstreamCheck.changedFilesVsUpstream;
        }
        if (isUninstall) {
          options.push(
            makeTrustCurrentOption({
              label: 'Trust current installation (Recommended)',
              description: 'Saves checksums for your installed files and continues.',
              isDefault: true,
            })
          );
          options.push(makeCleanUninstallOption({ useLatest: true, latestVersion: latestVer }));
          defaultOption = 'trust_current';
        } else {
          options.push(
            makeTrustCurrentOption({
              label: 'Trust current installation (Recommended)',
              description: 'Saves checksums for your installed files and continues without reinstalling.',
              isDefault: true,
            })
          );
          options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer }));
          defaultOption = 'trust_current';
        }
      } else {
        severity = 'error';
        headline = `Installed AIM Toolkit v${pinnedVer} changed locally, and v${pinnedVer} also changed on SourceForge.`;
        detail = 'Our verified copy is no longer available on SourceForge. Clean reinstalling the latest release is recommended.';
        if (isUninstall) {
          options.push(makeCleanUninstallOption({ isDefault: true, useLatest: true, latestVersion: latestVer }));
          options.push(
            makeTrustCurrentOption({
              label: 'Trust current installation (not recommended)',
              description: 'Updates the saved checksums to match your current files.',
              discouraged: true,
            })
          );
          defaultOption = 'clean_uninstall';
        } else {
          options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer, isDefault: true }));
          options.push(
            makeTrustCurrentOption({
              label: 'Trust current installation (not recommended)',
              description: 'Updates the saved checksums to match your current files.',
              discouraged: true,
            })
          );
          defaultOption = 'clean_reinstall_latest';
        }
      }
    } else {
      scenario = 'pinned_mismatch_upstream_unchanged';
      severity = 'error';
      headline = `Installed AIM Toolkit files do not match official v${pinnedVer}.`;
      detail =
        upstreamCheck?.status === 'pinned_unchanged'
          ? `SourceForge still serves the original v${pinnedVer}, so local files were unexpectedly modified or corrupted.`
          : `Local files do not match the official v${pinnedVer} release and may have been modified or corrupted.`;
      if (isUninstall) {
        options.push(makeCleanUninstallOption({ isDefault: true }));
        options.push(
          makeTrustCurrentOption({
            label: 'Trust current installation (not recommended)',
            description: 'Only choose this if you intentionally changed these files.',
            discouraged: true,
          })
        );
        defaultOption = 'clean_uninstall';
      } else {
        options.push(makeCleanReinstallPinnedOption({ isDefault: true }));
        if (hasDifferentLatest) {
          options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer }));
        }
        options.push(
          makeTrustCurrentOption({
            label: 'Trust current installation (not recommended)',
            description: 'Only choose this if you intentionally changed these files.',
            discouraged: true,
          })
        );
        defaultOption = 'clean_reinstall_pinned';
      }
    }
  } else if (upstreamCheck?.status === 'matched') {
    scenario = 'other_version_upstream_matched';
    severity = 'warn';
    headline = `Installed AIM Toolkit v${installedVer} matches the official SourceForge release.`;
    detail = `v${installedVer} is different from our verified release (v${pinnedVer}), but every file matches SourceForge and has valid driver signatures.`;
    if (isUninstall) {
      options.push(
        makeTrustCurrentOption({
          label: `Trust v${installedVer} & continue (Recommended)`,
          description: 'Saves checksums for your installed files and continues with uninstall.',
          isDefault: true,
        })
      );
      options.push(makeCleanUninstallOption({}));
      defaultOption = 'trust_current';
    } else {
      options.push(
        makeTrustCurrentOption({
          label: `Trust v${installedVer} & continue (Recommended)`,
          description: 'Saves checksums for your installed files and continues without reinstalling.',
          isDefault: true,
        })
      );
      options.push(makeCleanReinstallPinnedOption({}));
      if (hasDifferentLatest) {
        options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer }));
      }
      defaultOption = 'trust_current';
    }
  } else if (upstreamCheck?.status === 'mismatched') {
    scenario = 'other_version_upstream_mismatched';
    severity = 'error';
    headline = `Installed AIM Toolkit files do not match official v${installedVer || '?'}.`;
    detail = `Local files do not match the official v${installedVer} download on SourceForge and may have been modified or corrupted.`;
    if (Array.isArray(upstreamCheck.changedFiles) && upstreamCheck.changedFiles.length > 0) {
      diffFiles = upstreamCheck.changedFiles;
    }
    if (isUninstall) {
      options.push(makeCleanUninstallOption({ isDefault: true }));
      options.push(
        makeTrustCurrentOption({
          label: 'Trust current installation (not recommended)',
          description: 'Only choose this if you intentionally changed these files.',
          discouraged: true,
        })
      );
      defaultOption = 'clean_uninstall';
    } else {
      options.push(makeCleanReinstallPinnedOption({ isDefault: true }));
      if (hasDifferentLatest) {
        options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer }));
      }
      options.push(
        makeTrustCurrentOption({
          label: 'Trust current installation (not recommended)',
          description: 'Only choose this if you intentionally changed these files.',
          discouraged: true,
        })
      );
      defaultOption = 'clean_reinstall_pinned';
    }
  } else {
    scenario = 'other_version_unavailable';
    severity = 'warn';
    const verText = installedVer ? `v${installedVer}` : 'unknown version';
    const isUnrecorded = trust?.status === 'unrecorded';
    headline = isUnrecorded
      ? `Installed AIM Toolkit (${verText}) is not trusted yet and could not be checked on SourceForge.`
      : `Installed AIM Toolkit files changed (${trust?.recordedVersion || '?'} \u2192 ${installedVer || '?'}).`;
    detail = isUnrecorded
      ? `Could not download ${verText} from SourceForge to check it. Trust your installed copy or clean reinstall v${pinnedVer}.`
      : 'Installed files differ from the saved checksums. Review the changed files before continuing.';
    if (isUninstall) {
      if (isUnrecorded) {
        options.push(
          makeTrustCurrentOption({
            label: 'Trust current installation (Recommended)',
            description: 'Saves checksums for your installed files and continues.',
            isDefault: true,
          })
        );
        options.push(makeCleanUninstallOption({}));
        defaultOption = 'trust_current';
      } else {
        options.push(makeCleanUninstallOption({ isDefault: true }));
        options.push(
          makeTrustCurrentOption({
            label: 'Trust current installation',
            description: 'Updates the saved checksums to match your current files.',
          })
        );
        defaultOption = 'clean_uninstall';
      }
    } else if (isUnrecorded) {
      options.push(
        makeTrustCurrentOption({
          label: 'Trust current installation (Recommended)',
          description: 'Saves checksums for your installed files and continues.',
          isDefault: true,
        })
      );
      options.push(makeCleanReinstallPinnedOption({}));
      if (hasDifferentLatest) {
        options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer }));
      }
      defaultOption = 'trust_current';
    } else {
      options.push(makeCleanReinstallPinnedOption({ isDefault: true }));
      if (hasDifferentLatest) {
        options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer }));
      }
      options.push(
        makeTrustCurrentOption({
          label: 'Trust current installation',
          description: 'Updates the saved checksums to match your current files.',
        })
      );
      defaultOption = 'clean_reinstall_pinned';
    }
  }

  return {
    scenario,
    severity,
    headline,
    detail,
    installedVersion: installedVer,
    pinnedVersion: pinnedVer,
    latestVersion: latestVer,
    upstreamStatus: upstreamCheck?.status || null,
    defaultOption,
    options,
    affectedDisks,
    hasMountedDisks,
    diffFiles,
  };
}

export function buildPinnedUnavailablePlan({
  error,
  aimLatest = null,
  affectedDisks = [],
  alreadyInstalled = false,
  actionName = '',
}) {
  const pinnedVer = PINNED_AIM_RELEASE.version;
  const latestVer = aimLatest?.version || null;
  const latestLabel = latestVer ? `v${latestVer}` : 'latest release';
  const options = [];
  let defaultOption = alreadyInstalled ? 'clean_reinstall_latest' : 'install_latest';
  if (actionName === 'uninstall') {
    options.push(makeCleanUninstallOption({ isDefault: true, useLatest: true, latestVersion: latestVer }));
    defaultOption = 'clean_uninstall';
  } else if (alreadyInstalled) {
    options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer, isDefault: true }));
  } else {
    options.push({
      id: 'install_latest',
      label: `Install latest ${latestLabel} (unverified)`,
      description: 'Downloads the latest SourceForge release, checks official driver signatures, and saves its checksums.',
      submitButtonLabel: `Install ${latestLabel}`,
      buttonVariant: 'warn',
      destructive: false,
      discouraged: false,
      allowUnpinned: true,
    });
  }
  return {
    scenario: 'pinned_unavailable',
    severity: 'warn',
    headline: `Verified AIM Toolkit v${pinnedVer} is no longer available on SourceForge.`,
    detail: 'The download was removed or modified upstream.',
    installedVersion: null,
    pinnedVersion: pinnedVer,
    latestVersion: latestVer,
    upstreamStatus: 'pinned_unavailable',
    defaultOption,
    options,
    affectedDisks,
    hasMountedDisks: affectedDisks.some((d) => d.mounted),
    diffFiles: [],
  };
}

export async function preflightInstalledAimTrust(scanner, rawPayload = {}, ctx = {}) {
  const params = validateTrustResolutionParams(rawPayload);
  const {
    resolution,
    refreshTrustedAimHashes,
    expectedInstalledDigest,
    confirmCleanReinstall,
    forceDismount,
    allowUnpinnedInstaller,
  } = params;
  const {
    installer = null,
    configStore = null,
    actionName = '',
    jobAction = '',
    setJobProgress = null,
    preProbedSys = null,
  } = ctx || {};
  const progressAction = jobAction || actionName || 'preflight';

  let sys = preProbedSys;
  if (!sys) {
    if (typeof setJobProgress === 'function') {
      setJobProgress({
        action: progressAction,
        phase: 'inspecting-aim',
        message: 'Inspecting installed AIM Toolkit binaries & signatures…',
      });
    }
    sys = await scanner.detectSystemEnvironment();
  }
  const trust = sys?.aimToolkit?.trust ?? null;
  const cfg = configStore ? configStore.readConfigSync() : null;
  const scan = typeof scanner.getCachedScan === 'function' ? scanner.getCachedScan() : null;
  const affectedDisks = buildAffectedDisksSummary(sys, cfg, scan, actionName);

  // Verified (including exact pinned match awaiting silent High-IL HKLM auto-seed), not installed, or absent trust metadata
  if (!trust || trust.status === 'verified' || trust.status === 'not_installed') {
    return {
      mode: 'verified',
      refreshTrustedAimHashes: false,
      expectedInstalledDigest: '',
      cleanReinstall: false,
      changedSummary: [],
      affectedDisks,
      sys,
      trust,
    };
  }

  // Strictly block any attempt to trust_current / refreshTrustedAimHashes when Authenticode failed
  if (trust?.status === 'signature_invalid' && (resolution === 'trust_current' || refreshTrustedAimHashes)) {
    const details =
      Array.isArray(trust.signatureErrors) && trust.signatureErrors.length > 0
        ? trust.signatureErrors.join('; ')
        : 'Authenticode verification failed.';
    throw conflictError(`AIM Toolkit signed binary failed Authenticode verification: ${details}`);
  }

  // Clean reinstall / verified clean uninstall path
  if (
    resolution === 'clean_reinstall_pinned' ||
    resolution === 'clean_reinstall_latest' ||
    resolution === 'clean_uninstall'
  ) {
    if (!confirmCleanReinstall) {
      throw badRequest(`aimTrustResolution '${resolution}' requires confirmCleanReinstall: true.`);
    }
    if (resolution === 'clean_uninstall' && actionName !== 'uninstall') {
      throw badRequest("aimTrustResolution 'clean_uninstall' is only valid for uninstall.");
    }
    if (resolution === 'clean_reinstall_latest' && !allowUnpinnedInstaller) {
      throw badRequest("aimTrustResolution 'clean_reinstall_latest' requires allowUnpinnedInstaller: true.");
    }
    return {
      mode: resolution,
      cleanReinstall: true,
      aimSource:
        resolution === 'clean_reinstall_latest'
          ? 'latest'
          : resolution === 'clean_uninstall'
            ? allowUnpinnedInstaller
              ? 'latest'
              : 'pinned'
            : 'pinned',
      allowUnpinnedInstaller:
        resolution === 'clean_reinstall_latest' || resolution === 'clean_uninstall'
          ? Boolean(allowUnpinnedInstaller)
          : false,
      forceDismount,
      refreshTrustedAimHashes: false,
      expectedInstalledDigest: '',
      changedSummary: [],
      affectedDisks,
      sys,
      trust,
    };
  }

  // Explicit trust_current with matching digest
  if (
    (resolution === 'trust_current' || refreshTrustedAimHashes) &&
    (trust?.status === 'unrecorded' || trust?.status === 'drifted')
  ) {
    const actualDigest = String(trust.manifestSha256 || '').toUpperCase();
    if (actualDigest && expectedInstalledDigest === actualDigest) {
      const changedSummary =
        Array.isArray(trust?.changedFiles) && trust.changedFiles.length > 0
          ? trust.changedFiles.map((f) => `${f.name} (${f.kind})`)
          : trust?.status === 'unrecorded'
            ? ['unrecorded on-disk binaries']
            : [];
      return {
        mode: 'trust_current',
        refreshTrustedAimHashes: true,
        expectedInstalledDigest,
        cleanReinstall: false,
        changedSummary,
        affectedDisks,
        sys,
        trust,
      };
    }
  }

  // Unconfirmed unrecorded / drifted / signature_invalid (or stale digest): spot-fetch upstream if applicable & build resolution plan
  let upstreamCheck = null;
  let aimLatest = null;
  if (installer) {
    if (typeof installer.checkAimLatestRelease === 'function') {
      if (typeof setJobProgress === 'function') {
        setJobProgress({
          action: progressAction,
          phase: 'checking-aim-release',
          message: 'Checking latest AIM Toolkit release on SourceForge…',
        });
      }
      aimLatest = await installer.checkAimLatestRelease({ allowNetwork: true }).catch(() => null);
    }
    if (
      trust?.status !== 'signature_invalid' &&
      typeof installer.verifyInstalledAgainstUpstream === 'function' &&
      trust?.installedVersion
    ) {
      if (typeof setJobProgress === 'function') {
        setJobProgress({
          action: progressAction,
          phase: 'verifying-aim',
          message: `Verifying installed AIM Toolkit v${trust.installedVersion} against SourceForge…`,
        });
      }
      upstreamCheck = await installer
        .verifyInstalledAgainstUpstream({
          version: trust.installedVersion,
          installedFiles: trust.installedFiles || {},
          manifestSha256: trust.manifestSha256 || '',
        })
        .catch(() => null);
    }
  }

  const resolutionPlan = buildTrustResolutionPlan({
    trust,
    upstreamCheck,
    aimLatest,
    affectedDisks,
    actionName,
  });

  let msg;
  if (trust?.status === 'signature_invalid') {
    const details =
      Array.isArray(trust.signatureErrors) && trust.signatureErrors.length > 0
        ? trust.signatureErrors.join('; ')
        : 'Authenticode verification failed.';
    msg = `AIM Toolkit signed binary failed Authenticode verification: ${details}`;
  } else if (refreshTrustedAimHashes || resolution === 'trust_current') {
    msg = 'Installed AIM Toolkit binary manifest changed since inspection; please review and confirm the updated digest.';
  } else if (trust?.status === 'unrecorded') {
    msg = 'Installed AIM Toolkit binaries are not recorded in the trusted HKLM store. Confirmation is required before continuing.';
  } else {
    msg = 'Installed AIM Toolkit binaries have drifted from the trusted HKLM manifest. Confirmation is required before continuing.';
  }

  const err = conflictError(msg);
  err.code = 'AIM_TRUST_CONFIRM_REQUIRED';
  err.trust = trust;
  err.resolutionPlan = resolutionPlan;
  throw err;
}
