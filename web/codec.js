// H.264 level limits, in macroblocks per frame and macroblocks per second.
const levels = [
  [0x1f, 3600, 108000], [0x20, 5120, 216000], [0x28, 8192, 245760],
  [0x2a, 8704, 522240], [0x32, 22080, 589824], [0x33, 36864, 983040],
  [0x34, 36864, 2073600],
];

// HEVC Main levels through 6.2 (8K@120), in luma samples.
const hevcLevels = [
  [30, 36864, 552960], [60, 122880, 3686400], [63, 245760, 7372800],
  [90, 552960, 16588800], [93, 983040, 33177600], [120, 2228224, 66846720],
  [123, 2228224, 133693440], [150, 8912896, 267386880], [153, 8912896, 534773760],
  [156, 8912896, 1069547520], [180, 35651584, 1069547520], [183, 35651584, 2139095040],
  [186, 35651584, 4278190080],
];
const maxHEVCLevel = 180;

function hasValidVideoGeometry(display, fps) {
  return [display?.pixelWidth, display?.pixelHeight, fps].every((value) => Number.isFinite(value) && value > 0);
}

function hevcLevelIndex({ pixelWidth: width, pixelHeight: height }, fps) {
  const pixels = width * height;
  return hevcLevels.findIndex(([, frame, second]) =>
    pixels <= frame && pixels * fps <= second && Math.max(width, height) <= Math.sqrt(frame * 8));
}

export function requiredHEVCLevel(display, fps) {
  if (!hasValidVideoGeometry(display, fps)) return maxHEVCLevel;
  const level = hevcLevels[hevcLevelIndex(display, fps)]?.[0];
  return Math.min(maxHEVCLevel, level ?? maxHEVCLevel);
}

function fittedSize(width, height, fps, blockSize, frame, second, maxSide = Infinity) {
  const srcW = Math.max(2, Math.floor(width / 2) * 2);
  const srcH = Math.max(2, Math.floor(height / 2) * 2);
  const budget = Math.min(frame, Math.floor(second / fps));
  const fits = (w, h) =>
    Math.ceil(w / blockSize) * Math.ceil(h / blockSize) <= budget && Math.max(w, h) <= maxSide;
  if (fits(srcW, srcH)) return [srcW, srcH];
  let low = 0, high = 1;
  for (let i = 0; i < 40; i++) {
    const scale = (low + high) / 2;
    const w = Math.max(2, Math.floor((srcW * scale) / 2) * 2);
    const h = Math.max(2, Math.floor((srcH * scale) / 2) * 2);
    if (fits(w, h)) low = scale; else high = scale;
  }
  return [
    Math.max(2, Math.floor((srcW * low) / 2) * 2),
    Math.max(2, Math.floor((srcH * low) / 2) * 2),
  ];
}

const MC_CACHE_KEY = 'tr.mc.v2';

function readMediaCapCache() {
  try {
    const raw = localStorage.getItem(MC_CACHE_KEY);
    if (!raw) return { ua: navigator.userAgent, map: {} };
    const parsed = JSON.parse(raw);
    if (parsed && parsed.ua === navigator.userAgent && parsed.map && typeof parsed.map === 'object') {
      return parsed;
    }
  } catch {}
  return { ua: navigator.userAgent, map: {} };
}

async function cachedDecodingCheck(key, video, predicate) {
  const cache = readMediaCapCache();
  if (typeof cache.map[key] === 'boolean') return cache.map[key];
  const info = await navigator.mediaCapabilities.decodingInfo({ type: 'webrtc', video }).catch(() => null);
  if (!info) return false;
  const ok = Boolean(predicate(info));
  try {
    const fresh = readMediaCapCache();
    fresh.map[key] = ok;
    localStorage.setItem(MC_CACHE_KEY, JSON.stringify(fresh));
  } catch {}
  return ok;
}

function hasCompatibleHEVC(receiverCodecs, profileId = '1') {
  for (const { mimeType, sdpFmtpLine = '' } of receiverCodecs) {
    if (mimeType.toLowerCase() !== 'video/h265') continue;
    const fmtp = new Map(sdpFmtpLine.toLowerCase().split(';').map((field) => field.trim().split('=')));
    if ((fmtp.get('profile-id') ?? '1') === profileId &&
        (fmtp.get('tier-flag') ?? '0') === '0' &&
        (fmtp.get('tx-mode') ?? 'srst') === 'srst') {
      return true;
    }
  }
  return false;
}

export function hasMain10HEVC(receiverCodecs) {
  return hasCompatibleHEVC(receiverCodecs, '2');
}

export function sortVideoCodecs(localCodecs, preferred, autoHEVC, preferHdr = false) {
  const priority = (c) => {
    const name = String(c.mimeType).replace(/^video\//i, '').replaceAll('.', '').toUpperCase();
    if (name !== preferred) return (autoHEVC || preferHdr) && name === 'H264' ? 2 : 3;
    const fmtp = (c.sdpFmtpLine || '').toLowerCase();
    if (preferred === 'H265' && preferHdr) {
      return /(?:^|;)\s*profile-id=2(?:$|;)/.test(fmtp) ? 0 : 1;
    }
    return preferred === 'H264' && fmtp.includes('profile-level-id=6400') &&
      fmtp.includes('packetization-mode=1') ? 0 : 1;
  };
  return [...localCodecs].sort((a, b) => priority(a) - priority(b));
}

export async function probeHEVCLevel(display, fps, requirePowerEfficient = true, profileId = 1) {
  if (!globalThis.navigator?.mediaCapabilities?.decodingInfo || !hasValidVideoGeometry(display, fps)) return null;
  const { pixelWidth: width, pixelHeight: height } = display;
  const targetIdx = hevcLevelIndex(display, fps);
  const maxIdx = targetIdx === -1 ? hevcLevels.length - 1 : targetIdx;

  const base = profileId === 2 ? 'hevc10' : 'hevc';
  const prefix = requirePowerEfficient ? base : `${base}-s`;
  for (let i = maxIdx; i >= 0; i--) {
    const [level, frame, second] = hevcLevels[i];
    const [w, h] = fittedSize(width, height, fps, 1, frame, second, Math.sqrt(frame * 8));
    const video = {
      contentType: `video/H265;profile-id=${profileId};tx-mode=SRST;level-id=${level}`,
      width: w,
      height: h,
      framerate: fps,
      bitrate: Math.min(50000000, Math.round(w * h * fps * 0.12)),
    };
    const ok = await cachedDecodingCheck(
      `${prefix}:${level}:${w}x${h}@${fps}`,
      video,
      (info) => info.supported && info.smooth && (!requirePowerEfficient || info.powerEfficient)
    );
    if (ok) return level;
  }
  return null;
}

export async function supportsEfficientHEVC(hostCodecs, receiverCodecs, display, fps) {
  if (!hostCodecs.includes('H265')) return false;
  if (!hasCompatibleHEVC(receiverCodecs)) return false;

  const level = await probeHEVCLevel(display, fps, true);
  // Some browsers advertise HEVC in SDP but fail WebRTC MediaCapabilities probes.
  if (level === null) return true;
  const entry = hevcLevels.find(([lvl]) => lvl === level);
  if (!entry) return false;
  const [, frame, second] = entry;
  const [w, h] = fittedSize(display.pixelWidth, display.pixelHeight, fps, 1, frame, second, Math.sqrt(frame * 8));
  // A successful probe should cover at least 720p or the full display if smaller.
  const minAcceptablePixels = Math.min(display.pixelWidth * display.pixelHeight, 1280 * 720);
  return w * h >= minAcceptablePixels;
}

function applyH264LevelUpgrades(sdp, replacements) {
  if (!replacements.size) return sdp;
  return sdp.split('\r\n').map((line) =>
    line.startsWith('a=fmtp:') && line.includes('packetization-mode=1') ?
      line.replace(/profile-level-id=([0-9a-f]{6})\b/i,
        (original, id) => replacements.has(id) ? 'profile-level-id=' + replacements.get(id) : original) : line
  ).join('\r\n');
}

function applyHEVCLevelUpgrade(sdp, h265PTs, level, profileId = '1') {
  if (!level || !h265PTs.size) return sdp;
  return sdp.split('\r\n').map((line) => {
    const match = /^a=fmtp:(\d+)\s+(.*)$/.exec(line);
    if (!match || !h265PTs.has(match[1])) return line;
    const fmtp = new Map(match[2].toLowerCase().split(';').map((field) => field.trim().split('=')));
    if ((fmtp.get('profile-id') ?? '1') !== profileId ||
        (fmtp.get('tier-flag') ?? '0') !== '0' ||
        (fmtp.get('tx-mode') ?? 'srst') !== 'srst') {
      return line;
    }
    const currentLevel = Number(fmtp.get('level-id') ?? 93);
    if (level <= currentLevel) return line;
    if (/\blevel-id=\d+\b/i.test(line)) {
      return line.replace(/\blevel-id=\d+\b/i, 'level-id=' + level);
    }
    return `${line};level-id=${level}`;
  }).join('\r\n');
}

function applyOpusStereo(sdp) {
  const lines = sdp.split('\r\n');
  const out = [];
  for (let i = 0; i < lines.length; ) {
    if (!lines[i].startsWith('m=audio ')) {
      out.push(lines[i++]);
      continue;
    }
    let end = i + 1;
    while (end < lines.length && !lines[end].startsWith('m=')) end++;
    const section = lines.slice(i, end);
    const opusPTs = new Set();
    for (const line of section) {
      const m = /^a=rtpmap:(\d+)\s+opus\/48000\/2\b/i.exec(line);
      if (m) opusPTs.add(m[1]);
    }
    if (!opusPTs.size) {
      out.push(...section);
      i = end;
      continue;
    }
    const seenFmtp = new Set();
    for (const line of section) {
      const m = /^a=fmtp:(\d+)\s+(.*)$/.exec(line);
      if (m && opusPTs.has(m[1])) seenFmtp.add(m[1]);
    }
    for (const line of section) {
      const fmtpMatch = /^a=fmtp:(\d+)\s+(.*)$/.exec(line);
      if (fmtpMatch && opusPTs.has(fmtpMatch[1])) {
        const params = fmtpMatch[2].trim();
        if (!params) {
          out.push(`a=fmtp:${fmtpMatch[1]} stereo=1`);
        } else if (/(?:^|;)\s*stereo=/i.test(params)) {
          out.push(line);
        } else {
          out.push(params.endsWith(';')
            ? `a=fmtp:${fmtpMatch[1]} ${params}stereo=1`
            : `a=fmtp:${fmtpMatch[1]} ${params};stereo=1`);
        }
        continue;
      }
      out.push(line);
      const rtpmapMatch = /^a=rtpmap:(\d+)\s+opus\/48000\/2\b/i.exec(line);
      if (rtpmapMatch && !seenFmtp.has(rtpmapMatch[1])) {
        out.push(`a=fmtp:${rtpmapMatch[1]} stereo=1`);
      }
    }
    i = end;
  }
  return out.join('\r\n');
}

async function applyOfferCandidates(pc, offer, candidates) {
  const tried = new Set();
  for (const sdp of candidates) {
    if (tried.has(sdp)) continue;
    tried.add(sdp);
    try {
      await pc.setLocalDescription(sdp === offer.sdp ? offer : { type: offer.type, sdp });
      return;
    } catch (error) {
      if (error?.name !== 'InvalidModificationError' || sdp === offer.sdp) throw error;
    }
  }
}

export async function setAudioOffer(pc) {
  const offer = await pc.createOffer();
  await applyOfferCandidates(pc, offer, [applyOpusStereo(offer.sdp), offer.sdp]);
}

export async function setViewerOffer(pc, display, fps, codec, preferHdr = false) {
  const offer = await pc.createOffer();
  const normalizedCodec = String(codec || 'auto').toUpperCase();
  const wantH264 = normalizedCodec === 'AUTO' || normalizedCodec === 'H264';
  const wantH265 = normalizedCodec === 'AUTO' || normalizedCodec === 'H265' || normalizedCodec === 'HEVC';
  if (!wantH264 && !wantH265) {
    await applyOfferCandidates(pc, offer, [applyOpusStereo(offer.sdp), offer.sdp]);
    return { hevcLevel: null };
  }

  const replacements = new Map();
  let h264Work = Promise.resolve();
  if (wantH264 && globalThis.navigator?.mediaCapabilities?.decodingInfo && hasValidVideoGeometry(display, fps)) {
    const { pixelWidth: width, pixelHeight: height } = display;
    const blocks = Math.ceil(width / 16) * Math.ceil(height / 16);
    const targetIdx = levels.findIndex(([, frame, second]) => blocks <= frame && blocks * fps <= second);
    const maxIdx = targetIdx === -1 ? levels.length - 1 : targetIdx;
    const targetLevel = levels[maxIdx][0];

    // Chrome's default H.264 offer advertises 720p30 even on 4K60 hardware.
    // Check the actual decoder for each H.264 profile shared with VideoToolbox.
    const profileIDs = new Set([...offer.sdp.matchAll(/profile-level-id=((?:42e0|4d00|4d40|640c|6400)[0-9a-f]{2})\b/gi)]
      .map((m) => m[1]));
    h264Work = Promise.all([...profileIDs].map(async (id) => {
      const currentLevel = parseInt(id.slice(-2), 16);
      if (currentLevel >= targetLevel) return;
      for (let i = maxIdx; i >= 0; i--) {
        const [lvl, frame, second] = levels[i];
        if (lvl <= currentLevel) break;
        const higher = id.slice(0, 4) + lvl.toString(16).padStart(2, '0');
        const [w, h] = fittedSize(width, height, fps, 16, frame, second);
        const video = { contentType: 'video/H264;packetization-mode=1;profile-level-id=' + higher,
          width: w, height: h, framerate: fps, bitrate: Math.min(50000000, Math.round(w * h * fps * 0.12)) };
        const ok = await cachedDecodingCheck(`h264:${higher}:${w}x${h}@${fps}`, video,
          (info) => info.supported && info.smooth);
        if (ok) {
          replacements.set(id, higher);
          break;
        }
      }
    }));
  }

  const h265PTs = new Set(
    wantH265
      ? [...offer.sdp.matchAll(/^a=rtpmap:(\d+)\s+(?:H265|HEVC)\/90000\b/gim)].map((m) => m[1])
      : []
  );
  const hevcMainWork = h265PTs.size
    ? probeHEVCLevel(display, fps, normalizedCodec === 'AUTO', 1)
    : Promise.resolve(null);
  const hevcMain10Work = h265PTs.size && preferHdr
    ? probeHEVCLevel(display, fps, false, 2)
    : Promise.resolve(null);

  const [, verifiedMainLevel, verifiedMain10Level] = await Promise.all([h264Work, hevcMainWork, hevcMain10Work]);
  const targetLevel = h265PTs.size ? requiredHEVCLevel(display, fps) : null;
  const effectiveMainLevel = targetLevel !== null
    ? Math.min(maxHEVCLevel, Math.max(verifiedMainLevel ?? 0, targetLevel))
    : null;
  const effectiveMain10Level = preferHdr && targetLevel !== null
    ? Math.min(maxHEVCLevel, Math.max(verifiedMain10Level ?? 0, targetLevel))
    : null;

  const sdpWithH264 = applyH264LevelUpgrades(offer.sdp, replacements);
  let sdpWithVideo = applyHEVCLevelUpgrade(sdpWithH264, h265PTs, effectiveMainLevel, '1');
  if (preferHdr) sdpWithVideo = applyHEVCLevelUpgrade(sdpWithVideo, h265PTs, effectiveMain10Level, '2');
  const sdpWithAll = applyOpusStereo(sdpWithVideo);

  await applyOfferCandidates(pc, offer, [
    sdpWithAll,
    applyOpusStereo(sdpWithH264),
    sdpWithVideo,
    sdpWithH264,
    applyOpusStereo(offer.sdp),
    offer.sdp,
  ]);
  return { hevcLevel: preferHdr ? effectiveMain10Level : effectiveMainLevel };
}

export function createJitterBufferController(pc, isActive, options = {}) {
  const isNativeWebKit =
    options.isNativeWebKit ?? (typeof window !== 'undefined' && window.__macRemoteNativeViewer === true);
  const onDecodeStall = typeof options.onDecodeStall === 'function' ? options.onDecodeStall : null;
  let videoReceiver = null;
  let targetMs = null;
  let timer = null;
  let prevVideo = null;
  let stallStreak = 0;
  const apply = (ms) => {
    if (!videoReceiver || targetMs === ms) return;
    targetMs = ms;
    if ('playoutDelayHint' in videoReceiver) videoReceiver.playoutDelayHint = ms === null ? null : ms / 1000;
    if ('jitterBufferTarget' in videoReceiver) videoReceiver.jitterBufferTarget = ms;
  };
  const clearTimer = () => {
    if (timer) {
      clearTimeout(timer);
      timer = null;
    }
  };
  const stop = () => {
    clearTimer();
    prevVideo = null;
    stallStreak = 0;
  };
  const probe = async () => {
    if (!isActive() || !videoReceiver || pc.connectionState !== 'connected') return;
    try {
      const report = await pc.getStats();
      if (!isActive()) return;
      let pair = null;
      let inboundVideo = null;
      for (const r of report.values()) {
        if (!pair && r.type === 'candidate-pair' && (r.selected || (r.nominated && r.state === 'succeeded'))) {
          pair = r;
        } else if (!inboundVideo && r.type === 'inbound-rtp' && (r.kind === 'video' || r.mediaType === 'video')) {
          inboundVideo = r;
        }
      }
      const rttMs = Number.isFinite(pair?.currentRoundTripTime) ? pair.currentRoundTripTime * 1000 : null;
      if (isNativeWebKit) {
        if (rttMs !== null) {
          apply(rttMs >= 80 ? 50 : 20);
        }
      } else if (rttMs !== null) {
        if (rttMs >= 80) apply(50);
        else if (rttMs >= 20) apply(30);
        else if (rttMs < 3) apply(0);
        else if (rttMs < 15) apply(null);
      }
      if (isNativeWebKit && onDecodeStall && inboundVideo) {
        const cur = {
          framesReceived: Number(inboundVideo.framesReceived || 0),
          framesDecoded: Number(inboundVideo.framesDecoded || 0),
          jbDelay: Number(inboundVideo.jitterBufferDelay || 0),
          jbEmitted: Number(inboundVideo.jitterBufferEmittedCount || 0),
        };
        if (prevVideo) {
          const dRecv = cur.framesReceived - prevVideo.framesReceived;
          const dDec = cur.framesDecoded - prevVideo.framesDecoded;
          const dEmit = cur.jbEmitted - prevVideo.jbEmitted;
          const avgJbMs = dEmit >= 10 ? ((cur.jbDelay - prevVideo.jbDelay) / dEmit) * 1000 : 0;
          const stalled = (dRecv >= 10 && dDec === 0) || avgJbMs > 350;
          if (stalled) {
            stallStreak++;
            if (stallStreak >= 2) {
              stallStreak = 0;
              prevVideo = null;
              onDecodeStall(avgJbMs > 350 ? 'jitter-bloat' : 'decode-stall');
              return;
            }
          } else {
            stallStreak = 0;
          }
        }
        prevVideo = cur;
      }
    } catch {}
  };
  const schedule = (delayMs, step = 0) => {
    clearTimer();
    if (!isActive() || pc.connectionState !== 'connected') return;
    timer = setTimeout(async () => {
      timer = null;
      await probe();
      const steadyMs = isNativeWebKit ? 2500 : 5000;
      schedule(step === 0 ? 400 : (step === 1 ? 900 : steadyMs), step + 1);
    }, delayMs);
  };
  return {
    setReceiver(receiver) { videoReceiver = receiver || null; },
    start() { schedule(200, 0); },
    stop,
  };
}

export function codecName(name) {
  return String(name)
    .replace(/^video\//i, '')
    .replaceAll('.', '')
    .toUpperCase();
}

export function isHevcDecodeFailure({
  diagBefore,
  diagAfter,
  keyframeRequested,
  codecPref,
  hostSupportsH264,
  alreadyFellBack,
  streamReady,
} = {}) {
  if (!diagBefore || !diagAfter) return false;
  return (
    codecPref === 'auto' &&
    !alreadyFellBack &&
    hostSupportsH264 === true &&
    keyframeRequested === true &&
    /h265|hevc/i.test(diagAfter.codec || '') &&
    !streamReady &&
    diagAfter.framesDecoded === 0 &&
    Math.max(diagBefore.packetsLost || 0, diagAfter.packetsLost || 0) === 0 &&
    (diagAfter.framesReceived || 0) >= 2 &&
    (diagAfter.packetsReceived || 0) >= 30 &&
    (diagAfter.framesReceived || 0) - (diagBefore.framesReceived || 0) >= 2 &&
    (diagAfter.packetsReceived || 0) - (diagBefore.packetsReceived || 0) >= 15
  );
}

export function createHevcFallbackTracker() {
  let zeroDecodeSessions = 0;
  return {
    reset() {
      zeroDecodeSessions = 0;
    },
    get count() {
      return zeroDecodeSessions;
    },
    record(args) {
      zeroDecodeSessions = isHevcDecodeFailure(args) ? zeroDecodeSessions + 1 : 0;
      return zeroDecodeSessions >= 2;
    },
  };
}
