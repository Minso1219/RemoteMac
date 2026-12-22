import assert from 'node:assert/strict';
import test from 'node:test';
import { requiredHEVCLevel, setViewerOffer, supportsEfficientHEVC } from '../../web/codec.js';

const display4K = { pixelWidth: 3840, pixelHeight: 2160 };
const mainCodec = { mimeType: 'video/H265', sdpFmtpLine: 'profile-id=1;tx-mode=SRST;level-id=93' };

function mockMediaCapabilities(t, decodingInfo) {
  const storage = new Map();
  const globals = {
    navigator: { userAgent: 'HEVC test', mediaCapabilities: decodingInfo && { decodingInfo: t.mock.fn(decodingInfo) } },
    localStorage: { getItem: (key) => storage.get(key), setItem: (key, value) => storage.set(key, value) },
  };
  for (const [name, value] of Object.entries(globals)) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, name);
    Object.defineProperty(globalThis, name, { value, configurable: true });
    t.after(() => {
      if (previous) Object.defineProperty(globalThis, name, previous);
      else delete globalThis[name];
    });
  }
  return storage;
}

function mockPeer(t, sdp) {
  return {
    createOffer: async () => ({ type: 'offer', sdp }),
    setLocalDescription: t.mock.fn(async () => {}),
  };
}

test('required HEVC level accounts for frame size, sample rate, and longest side', () => {
  const display1080p = { pixelWidth: 1920, pixelHeight: 1080 };
  assert.equal(requiredHEVCLevel(display1080p, 30), 120);
  assert.equal(requiredHEVCLevel(display1080p, 60), 123);
  assert.equal(requiredHEVCLevel(display4K, 60), 153);
  assert.equal(requiredHEVCLevel({ pixelWidth: 2500, pixelHeight: 80 }, 30), 93);
  assert.equal(requiredHEVCLevel({ pixelWidth: 7680, pixelHeight: 4320 }, 60), 180);
  assert.equal(requiredHEVCLevel({ pixelWidth: 12000, pixelHeight: 9000 }, 120), 180);
  assert.equal(requiredHEVCLevel(undefined, 60), 180);
  assert.equal(requiredHEVCLevel({ pixelWidth: 0, pixelHeight: Infinity }, 60), 180);
  assert.equal(requiredHEVCLevel(display4K, NaN), 180);
});

test('auto and explicit HEVC offers use the display level despite a lower probe result', async (t) => {
  mockMediaCapabilities(t, async ({ video }) => ({
    supported: video.contentType.endsWith('level-id=93'), smooth: true, powerEfficient: true,
  }));
  const sdp = ['m=video 9 UDP/TLS/RTP/SAVPF 104', 'a=rtpmap:104 H265/90000',
    `a=fmtp:104 ${mainCodec.sdpFmtpLine}`, ''].join('\r\n');

  for (const codec of ['auto', 'H265']) {
    const pc = mockPeer(t, sdp);
    assert.deepEqual(await setViewerOffer(pc, display4K, 60, codec), { hevcLevel: 153 });
    assert.match(pc.setLocalDescription.mock.calls[0].arguments[0].sdp, /a=fmtp:104 .*level-id=153\r\n/);
  }
  assert.equal(await supportsEfficientHEVC(['H265'], [mainCodec], display4K, 60), false);
});

test('HEVC probes ignore negative entries from the old cache', async (t) => {
  const storage = mockMediaCapabilities(t, async () => ({ supported: true, smooth: true, powerEfficient: true }));
  const key = 'hevc:153:3840x2160@60';
  storage.set('tr.mc.v1', JSON.stringify({ ua: 'HEVC test', map: { [key]: false } }));
  assert.equal(await supportsEfficientHEVC(['H265'], [mainCodec], display4K, 60), true);
  assert.equal(navigator.mediaCapabilities.decodingInfo.mock.callCount(), 1);
  assert.equal(JSON.parse(storage.get('tr.mc.v2')).map[key], true);
});

test('auto HEVC accepts a compatible receiver when every probe fails', async (t) => {
  mockMediaCapabilities(t, async () => ({ supported: false }));
  assert.equal(await supportsEfficientHEVC(['H265'], [mainCodec], display4K, 60), true);
  assert.equal(await supportsEfficientHEVC(['H264'], [mainCodec], display4K, 60), false);
  assert.equal(await supportsEfficientHEVC(['H265'], [{ ...mainCodec, sdpFmtpLine: 'profile-id=2' }], display4K, 60), false);
});

test('HDR upgrades both compatible profiles when MediaCapabilities is unavailable', async (t) => {
  mockMediaCapabilities(t);
  const sdp = ['m=video 9 UDP/TLS/RTP/SAVPF 104 105', 'a=rtpmap:104 H265/90000',
    `a=fmtp:104 ${mainCodec.sdpFmtpLine}`, 'a=rtpmap:105 H265/90000',
    'a=fmtp:105 profile-id=2;tx-mode=SRST;level-id=120', ''].join('\r\n');
  const pc = mockPeer(t, sdp);
  assert.deepEqual(await setViewerOffer(pc, display4K, 60, 'auto', true), { hevcLevel: 153 });
  const localSDP = pc.setLocalDescription.mock.calls[0].arguments[0].sdp;
  assert.match(localSDP, /a=fmtp:104 profile-id=1;tx-mode=SRST;level-id=153\r\n/);
  assert.match(localSDP, /a=fmtp:105 profile-id=2;tx-mode=SRST;level-id=153\r\n/);
  assert.deepEqual(await setViewerOffer(mockPeer(t, sdp), display4K, 60, 'H264'), { hevcLevel: null });
});
