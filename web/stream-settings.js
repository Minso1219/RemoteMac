export const BITRATE_TIERS = new Map([
  ['auto', 40],
  ['40', 40],
  ['20', 20],
  ['12', 12],
  ['6', 6],
]);

export const FPS_OPTIONS = [120, 90, 60, 30];

export function availableFps(hostHz, viewerHz) {
  const cap = Math.min(Number(hostHz) || 60, viewerHz);
  return FPS_OPTIONS.filter((fps) => fps <= 60 || fps <= cap);
}

export function migrateStreamPreferences(saved) {
  let bitrateTier = BITRATE_TIERS.has(saved.bitrateTier) ? saved.bitrateTier : 'auto';
  let fps = FPS_OPTIONS.includes(saved.fps) ? saved.fps : null;
  const oldBitrate = String(saved.maxBitrate ?? '');
  const dataSaver = saved.dataSaver === true ||
    (saved.dataSaver === undefined && saved.bitrateTier === undefined &&
      (oldBitrate === '1' || oldBitrate === '6' || (typeof saved.fps === 'number' && saved.fps <= 30)));
  if (dataSaver && saved.bitrateTier === undefined) {
    bitrateTier = '6';
    fps = 30;
  }
  return { bitrateTier, fps, dataSaver: dataSaver && bitrateTier === '6' && fps === 30 };
}

export function resolveStreamMode(prefs, hostHz, viewerHz) {
  const requestedFps = prefs?.fps ?? 60;
  return {
    fps: availableFps(hostHz, viewerHz).find((fps) => fps <= requestedFps) ?? 60,
    maxBitrateMbps: BITRATE_TIERS.get(prefs?.bitrateTier) ?? BITRATE_TIERS.get('auto'),
  };
}
