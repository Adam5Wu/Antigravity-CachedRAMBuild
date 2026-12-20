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
        impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB, CRB managed): will be unmounted and removed; all files in RAM will be lost.`;
      } else {
        impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB, CRB managed): active builds, caches, and plugin data in RAM will be wiped, then remounted cleanly.`;
      }
    } else if (persistentConfig) {
      if (isUninstall) {
        impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB, external persistent config): will be unmounted; all files in RAM will be lost.`;
      } else {
        impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB, external persistent config): all files in RAM will be lost, then the drive letter will remount empty (HKLM config preserved).`;
      }
    } else {
      impactSummary = `${driveLetter}:\\ (${label}, ${sizeGB} GB, external ephemeral / no HKLM config): all files in RAM AND the drive letter will be lost.`;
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
    confirmCheckboxLabel: discouraged
      ? 'I understand these binaries contradict the official release and still want to trust them in HKLM'
      : 'Trust current on-disk AIM Toolkit binaries and record their digests in HKLM',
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
    label: `Clean re-install pinned v${PINNED_AIM_RELEASE.version} (Recommended)`,
    description: `Downloads verified v${PINNED_AIM_RELEASE.version}, tears down using staged verified binaries, purges C:\\Program Files\\AIM Toolkit, and reinstalls.`,
    confirmCheckboxLabel: `I understand all files on mounted AIM RAMDisks will be lost during clean re-install of v${PINNED_AIM_RELEASE.version}`,
    submitButtonLabel: `Clean Re-install v${PINNED_AIM_RELEASE.version}`,
    buttonVariant: 'danger',
    destructive: true,
    discouraged: false,
    allowUnpinned: false,
  };
}

function makeCleanReinstallLatestOption({ latestVersion, isDefault = false }) {
  const verLabel = latestVersion ? `v${latestVersion}` : 'latest SourceForge release';
  return {
    id: 'clean_reinstall_latest',
    label: `Download ${verLabel} & clean re-install (unpinned)`,
    description: `Downloads ${verLabel} (unpinned), tears down using staged verified binaries, purges C:\\Program Files\\AIM Toolkit, and reinstalls.`,
    confirmCheckboxLabel: `I understand ${verLabel} is unpinned (unsigned utilities) and all files on mounted AIM RAMDisks will be lost`,
    submitButtonLabel: `Clean Re-install ${verLabel}`,
    buttonVariant: 'danger',
    destructive: true,
    discouraged: false,
    allowUnpinned: true,
  };
}

function makeCleanUninstallOption({ isDefault = false, useLatest = false, latestVersion = null }) {
  if (useLatest) {
    const verLabel = latestVersion ? `v${latestVersion}` : 'latest SourceForge release';
    return {
      id: 'clean_uninstall',
      label: `Download ${verLabel} & verified clean uninstall (unpinned)`,
      description: `Downloads ${verLabel} (unpinned), verifies Arsenal/WHQL Authenticode, tears down via staged verified binaries (never executes on-disk config.exe), and purges C:\\Program Files\\AIM Toolkit.`,
      confirmCheckboxLabel: `I understand ${verLabel} is unpinned (unsigned utilities) and all files on the RAMDisk will be lost`,
      submitButtonLabel: `Clean Uninstall (${verLabel})`,
      buttonVariant: 'danger',
      destructive: true,
      discouraged: false,
      allowUnpinned: true,
    };
  }
  return {
    id: 'clean_uninstall',
    label: 'Verified clean uninstall (via staged binaries)',
    description:
      'Downloads verified AIM Toolkit, dismounts disks and removes the driver using staged verified binaries (never executes on-disk config.exe), and purges C:\\Program Files\\AIM Toolkit.',
    confirmCheckboxLabel: 'I understand all files on the RAMDisk will be lost and AIM Toolkit will be cleanly uninstalled',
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
        : 'Authenticode verification failed.';
    headline = `AIM Toolkit signed binary failed Authenticode verification: ${sigErrs}`;
    detail =
      'Arsenal/WHQL Authenticode checks cannot be bypassed. Do NOT run the on-disk uninstaller; use a verified clean re-install or clean uninstall instead.';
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
        headline = `Upstream AIM Toolkit v${pinnedVer} appears to have changed (or was removed) on SourceForge.`;
        detail =
          'Our pinned archive anchor no longer matches SourceForge, and no HKLM trust record exists yet. You can explicitly trust your current installation or switch to the latest SourceForge release.';
        if (Array.isArray(upstreamCheck.changedFilesVsUpstream)) {
          diffFiles = upstreamCheck.changedFilesVsUpstream;
        }
        if (isUninstall) {
          options.push(
            makeTrustCurrentOption({
              label: 'Trust current installation & continue',
              description: 'Records the current on-disk binary digests into HKLM.',
              isDefault: true,
            })
          );
          options.push(makeCleanUninstallOption({ useLatest: true, latestVersion: latestVer }));
          defaultOption = 'trust_current';
        } else {
          options.push(
            makeTrustCurrentOption({
              label: 'Explicitly trust current installation (Default)',
              description: 'Records the current on-disk binary digests into HKLM and continues without reinstalling.',
              isDefault: true,
            })
          );
          options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer }));
          defaultOption = 'trust_current';
        }
      } else {
        severity = 'error';
        headline = `Installed AIM Toolkit v${pinnedVer} drifted from HKLM, and upstream v${pinnedVer} also changed on SourceForge.`;
        detail = 'Our pinned trust anchor is no longer available upstream. Clean re-installing the latest release is recommended.';
        if (isUninstall) {
          options.push(makeCleanUninstallOption({ isDefault: true, useLatest: true, latestVersion: latestVer }));
          options.push(
            makeTrustCurrentOption({
              label: 'Explicitly trust current installation',
              description: 'Refreshes the HKLM trusted record with the current on-disk binaries.',
              discouraged: true,
            })
          );
          defaultOption = 'clean_uninstall';
        } else {
          options.push(makeCleanReinstallLatestOption({ latestVersion: latestVer, isDefault: true }));
          options.push(
            makeTrustCurrentOption({
              label: 'Explicitly trust current installation',
              description: 'Refreshes the HKLM trusted record with the current on-disk binaries.',
              discouraged: true,
            })
          );
          defaultOption = 'clean_reinstall_latest';
        }
      }
    } else {
      scenario = 'pinned_mismatch_upstream_unchanged';
      severity = 'error';
      headline = `Installed AIM Toolkit binaries do NOT match official pinned v${pinnedVer} — possible tampering or corruption.`;
      detail =
        upstreamCheck?.status === 'pinned_unchanged'
          ? `Confirmed SourceForge still serves the unchanged pinned v${pinnedVer} archive, so the files in C:\\Program Files\\AIM Toolkit do not match what v${pinnedVer} claims to be. Do NOT run the on-disk uninstaller.`
          : `On-disk files contradict official pinned v${pinnedVer}. Because C:\\Program Files\\AIM Toolkit is admin-writable only, treat unexpected changes as suspicious and avoid running the on-disk uninstaller.`;
      if (isUninstall) {
        options.push(makeCleanUninstallOption({ isDefault: true }));
        options.push(
          makeTrustCurrentOption({
            label: 'Explicitly trust current installation (discouraged)',
            description: 'Records the mismatched on-disk binaries into HKLM before running on-disk config.exe.',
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
            label: 'Explicitly trust current installation (highly discouraged)',
            description: 'Only choose this if you personally modified or verified these exact files.',
            discouraged: true,
          })
        );
        defaultOption = 'clean_reinstall_pinned';
      }
    }
  } else if (upstreamCheck?.status === 'matched') {
    scenario = 'other_version_upstream_matched';
    severity = 'warn';
    headline = `Current installation verified to match official AIM Toolkit v${installedVer} on SourceForge.`;
    detail = `Installed v${installedVer} is not our pinned release (v${pinnedVer}), but every on-disk binary matches SourceForge's official v${installedVer} package with valid Arsenal/WHQL signatures.`;
    if (isUninstall) {
      options.push(
        makeTrustCurrentOption({
          label: `Trust verified v${installedVer} & continue`,
          description: 'Records the verified digests into HKLM and proceeds with uninstall.',
          isDefault: true,
        })
      );
      options.push(makeCleanUninstallOption({}));
      defaultOption = 'trust_current';
    } else {
      options.push(
        makeTrustCurrentOption({
          label: `Trust verified v${installedVer} & continue (Recommended)`,
          description: 'Records the verified digests into HKLM and proceeds without reinstalling.',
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
    headline = `Installed AIM Toolkit binaries do NOT match official SourceForge v${installedVer || '?'} — possible tampering or corruption.`;
    detail = `On-disk files in C:\\Program Files\\AIM Toolkit do not match the official v${installedVer} archive on SourceForge. Do NOT run the on-disk uninstaller.`;
    if (Array.isArray(upstreamCheck.changedFiles) && upstreamCheck.changedFiles.length > 0) {
      diffFiles = upstreamCheck.changedFiles;
    }
    if (isUninstall) {
      options.push(makeCleanUninstallOption({ isDefault: true }));
      options.push(
        makeTrustCurrentOption({
          label: 'Explicitly trust current installation (discouraged)',
          description: 'Records the mismatched on-disk binaries into HKLM before running on-disk config.exe.',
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
          label: 'Explicitly trust current installation (highly discouraged)',
          description: 'Only choose this if you personally modified or verified these exact files.',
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
      ? `Installed AIM Toolkit (${verText}) has no HKLM trust record and could not be verified against SourceForge.`
      : `Installed AIM Toolkit (${verText}) drifted from the HKLM trusted record (${trust?.recordedVersion || '?'} → ${installedVer || '?'}).`;
    detail = isUnrecorded
      ? `Unable to spot-fetch ${verText} from SourceForge right now. You can trust the current installation or clean re-install pinned v${pinnedVer}.`
      : `On-disk binaries differ from your recorded HKLM trust store. Review the changed files before choosing how to proceed.`;
    if (isUninstall) {
      if (isUnrecorded) {
        options.push(
          makeTrustCurrentOption({
            label: 'Trust current installation & continue',
            description: 'Records the current on-disk binary digests into HKLM.',
            isDefault: true,
          })
        );
        options.push(makeCleanUninstallOption({}));
        defaultOption = 'trust_current';
      } else {
        options.push(makeCleanUninstallOption({ isDefault: true }));
        options.push(
          makeTrustCurrentOption({
            label: 'Trust current installation & continue',
            description: 'Refreshes the HKLM trusted record with the current on-disk binaries.',
          })
        );
        defaultOption = 'clean_uninstall';
      }
    } else if (isUnrecorded) {
      options.push(
        makeTrustCurrentOption({
          label: 'Trust current installation & continue',
          description: 'Records the current on-disk binary digests into HKLM.',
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
          label: 'Trust current installation & refresh HKLM digests',
          description: 'Refreshes the HKLM trusted record with the current on-disk binaries.',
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
  const latestLabel = latestVer ? `v${latestVer}` : 'latest SourceForge release';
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
      label: `Download & install ${latestLabel} (unpinned)`,
      description: `Downloads ${latestLabel} from SourceForge, verifies Arsenal/WHQL Authenticode, installs it, and records its binary digests in HKLM.`,
      confirmCheckboxLabel: `I understand pinned v${pinnedVer} is unavailable and ${latestLabel} is unpinned (unsigned utilities)`,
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
    headline: `Pinned AIM Toolkit v${pinnedVer} could not be fetched as trusted from SourceForge.`,
    detail: error?.message || `The pinned v${pinnedVer} archive was removed or modified upstream.`,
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
  const { installer = null, configStore = null, actionName = '', setJobProgress = null } = ctx || {};

  const sys = await scanner.detectSystemEnvironment();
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
      aimLatest = await installer.checkAimLatestRelease({ allowNetwork: true }).catch(() => null);
    }
    if (
      trust?.status !== 'signature_invalid' &&
      typeof installer.verifyInstalledAgainstUpstream === 'function' &&
      trust?.installedVersion
    ) {
      if (typeof setJobProgress === 'function') {
        setJobProgress({
          action: actionName || 'preflight',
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
