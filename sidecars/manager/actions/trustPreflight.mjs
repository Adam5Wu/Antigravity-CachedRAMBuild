import { conflictError, validateTrustRefreshParams } from '../config.mjs';

export async function preflightInstalledAimTrust(scanner, rawPayload = {}) {
  const { refreshTrustedAimHashes, expectedInstalledDigest } = validateTrustRefreshParams(rawPayload);
  const sys = await scanner.detectSystemEnvironment();
  const trust = sys?.aimToolkit?.trust ?? null;

  if (trust?.status === 'signature_invalid') {
    const details =
      Array.isArray(trust.signatureErrors) && trust.signatureErrors.length > 0
        ? trust.signatureErrors.join('; ')
        : 'Authenticode verification failed.';
    throw conflictError(`AIM Toolkit signed binary failed Authenticode verification: ${details}`);
  }

  if (trust?.status === 'unrecorded' || trust?.status === 'drifted') {
    const actualDigest = String(trust.manifestSha256 || '').toUpperCase();
    if (!refreshTrustedAimHashes || !actualDigest || expectedInstalledDigest !== actualDigest) {
      let msg;
      if (refreshTrustedAimHashes) {
        msg = 'Installed AIM Toolkit binary manifest changed since inspection; please review and confirm the updated digest.';
      } else if (trust.status === 'unrecorded') {
        msg = 'Installed AIM Toolkit binaries are not recorded in the trusted HKLM store. Confirmation is required before continuing.';
      } else {
        msg = 'Installed AIM Toolkit binaries have drifted from the trusted HKLM manifest. Confirmation is required before continuing.';
      }
      const err = conflictError(msg);
      err.code = 'AIM_TRUST_CONFIRM_REQUIRED';
      err.trust = trust;
      throw err;
    }
  }

  const changedSummary = Array.isArray(trust?.changedFiles) && trust.changedFiles.length > 0
    ? trust.changedFiles.map((f) => `${f.name} (${f.kind})`)
    : trust?.status === 'unrecorded'
      ? ['unrecorded on-disk binaries']
      : [];

  return {
    refreshTrustedAimHashes,
    expectedInstalledDigest,
    changedSummary,
    sys,
    trust,
  };
}
