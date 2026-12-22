import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import { codecName } from '../../web/codec.js';
import { installPanels } from '../../web/panels.js';
import { displayModeControls, groupDisplayModes } from '../../web/display-mode.js';
import { availableFps, migrateStreamPreferences, resolveStreamMode } from '../../web/stream-settings.js';
import { createZoom } from '../../web/zoom.js';

function stubGlobals(t, globals) {
  for (const [name, value] of Object.entries(globals)) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, name);
    Object.defineProperty(globalThis, name, { value, configurable: true });
    t.after(() => {
      if (previous) Object.defineProperty(globalThis, name, previous);
      else delete globalThis[name];
    });
  }
}

test('touch zoom fits the entire video, supports pinch and pan, and remeasures', (t) => {
  stubGlobals(t, {
    window: { devicePixelRatio: 2, addEventListener() {} },
    ResizeObserver: class { observe() {} },
    matchMedia: () => ({ addEventListener() {} }),
  });

  let viewport = { left: 10, top: 20, width: 200, height: 200 };
  const stage = { getBoundingClientRect: () => viewport };
  const video = { videoWidth: 400, videoHeight: 200, style: {}, addEventListener() {} };
  const zoom = createZoom(stage, video);

  assert.equal(zoom.isZoomed, false);
  zoom.panBy(500, 500);
  assert.deepEqual(zoom.frame, { left: 10, top: 70, width: 200, height: 100 });

  const center = { x: 110, y: 120 };
  zoom.zoomAt(2, center);
  assert.equal(zoom.isZoomed, true);
  assert.deepEqual(zoom.frame, { left: -90, top: 20, width: 400, height: 200 });
  zoom.panBy(500, 500);
  assert.deepEqual(zoom.frame, { left: 10, top: 20, width: 400, height: 200 });
  zoom.panBy(-500, -500);
  assert.deepEqual(zoom.frame, { left: -190, top: 20, width: 400, height: 200 });

  zoom.zoomAt(1, center);
  viewport = { ...viewport, width: 400, height: 100 };
  zoom.measure();
  assert.equal(zoom.isZoomed, false);
  assert.deepEqual(zoom.frame, { left: 110, top: 20, width: 200, height: 100 });
});

function mountDisplayModes(t, host) {
  const element = (dataset = {}) => ({
    dataset,
    attributes: {},
    isConnected: true,
    setAttribute(name, value) { this.attributes[name] = value; },
    replaceChildren() {},
    append() {},
  });
  const layoutButtons = [element({ mirror: 'true' }), element({ mirror: 'false' })];
  const layout = { querySelectorAll: () => layoutButtons };
  const nodes = Object.fromEntries(
    ['[data-scale-note]', '[data-resolutions]', '[data-match]', '[data-restore]', '.modeActions',
      '[data-virtual]', '[data-message]'].map((selector) => [selector, element()]),
  );
  nodes['[data-virtual-layout]'] = layout;
  const box = {
    isConnected: true,
    querySelector: (selector) => nodes[selector],
    querySelectorAll: () => [],
  };
  const assign = t.mock.fn();
  stubGlobals(t, {
    document: {
      getElementById: (id) => id === 'displayMode'
        ? { content: { firstElementChild: { cloneNode: () => box } } }
        : null,
      addEventListener() {},
      createElement: () => element(),
    },
    window: { devicePixelRatio: 2, __trInitialStatus: host, addEventListener() {} },
    screen: { width: 1440, height: 900 },
    location: { assign },
  });
  const stop = displayModeControls({ append() {} }, host.displays[0].id, () => {}, host);
  t.after(stop);
  return { layout, layoutButtons, useVirtual: nodes['[data-virtual]'], assign };
}

const virtualDisplay = {
  id: 'virtual', width: 1440, height: 900, pixelWidth: 2880, pixelHeight: 1800, isVirtual: true, mirrored: true,
};

for (const hasVirtual of [false, true]) {
  test(`Use a virtual display requests Mirror by default when ${hasVirtual ? 'switching' : 'creating'}`, async (t) => {
    const physical = { id: 'physical', width: 1920, height: 1080, pixelWidth: 1920, pixelHeight: 1080, modes: [[1920, 1080, 1]] };
    const host = { platform: 'macos', displays: hasVirtual ? [physical, virtualDisplay] : [physical] };
    const { layout, useVirtual, assign } = mountDisplayModes(t, host);
    const fetch = t.mock.method(globalThis, 'fetch', async () => Response.json(virtualDisplay));
    assert.equal(layout.hidden, true);
    assert.equal(useVirtual.hidden, false);
    await useVirtual.onclick();
    await new Promise((resolve) => setImmediate(resolve));
    const [{ arguments: [path, request] }] = fetch.mock.calls;
    assert.equal(path, hasVirtual ? '/api/displays/virtual/mode' : '/api/displays');
    assert.equal(request.method, 'POST');
    assert.deepEqual(JSON.parse(request.body), { width: 1440, height: 900, hiDPI: true, mirror: true });
    assert.equal(assign.mock.calls[0].arguments[0], '/display/virtual');
  });
}

test('the virtual layout toggle posts both layouts and reflects the host response', async (t) => {
  const { layout, layoutButtons: [single, dual] } = mountDisplayModes(t, { platform: 'macos', displays: [virtualDisplay] });
  const fetch = t.mock.method(globalThis, 'fetch', async (_path, { body }) =>
    Response.json({ ...virtualDisplay, mirrored: JSON.parse(body).mirror }));
  assert.equal(layout.hidden, false);
  assert.equal(single.attributes['aria-pressed'], 'true');
  assert.equal(dual.attributes['aria-pressed'], 'false');
  await dual.onclick();
  assert.equal(single.attributes['aria-pressed'], 'false');
  assert.equal(dual.attributes['aria-pressed'], 'true');
  await single.onclick();
  assert.equal(single.attributes['aria-pressed'], 'true');
  assert.equal(dual.attributes['aria-pressed'], 'false');
  assert.deepEqual(fetch.mock.calls.map(({ arguments: [path, request] }) => [
    path, request.method, JSON.parse(request.body),
  ]), [false, true].map((mirror) => [
    '/api/displays/virtual/mode', 'POST', { width: 1440, height: 900, hiDPI: true, mirror },
  ]));
});

test('the display panel creates virtual displays in Mirror mode on touch viewers', async (t) => {
  const element = () => ({
    children: [],
    dataset: {},
    isConnected: true,
    append(...children) { this.children.push(...children); },
    replaceChildren(...children) { this.children = children; },
    querySelector() { return null; },
    querySelectorAll() { return []; },
    setAttribute() {},
    addEventListener() {},
    show() { this.open = true; },
    close() { this.open = false; },
  });
  const nodes = Object.fromEntries(
    ['panelContent', 'updateButton', 'displayButton', 'qualityButton'].map((id) => [id, element()]),
  );
  const host = { platform: 'macos', displays: [], displayModes: false };
  stubGlobals(t, {
    document: { getElementById: (id) => nodes[id], createElement: element, addEventListener() {} },
    window: { devicePixelRatio: 2, __trInitialStatus: host },
    screen: { width: 1440, height: 900 },
  });
  const fetch = t.mock.method(globalThis, 'fetch', async () => Response.json(virtualDisplay));
  const selectDisplay = t.mock.fn();
  const panels = installPanels({
    panel: element(),
    touchViewer: true,
    getPrefs: () => ({}),
    getDisplay: () => ({ id: 'physical' }),
    getHost: () => host,
    setHost() {},
    beginSelection: () => 1,
    getSelectionGeneration: () => 0,
    isSelectionCurrent: () => true,
    selectDisplay,
    input: { releaseAll() {} },
    clearHideTimer() {},
  });
  await panels.openDisplayPanel();
  const add = nodes.panelContent.children[0].children.find((child) => child.className === 'addVirtualRow');
  await add.onclick();
  const [{ arguments: [path, request] }] = fetch.mock.calls;
  assert.equal(path, '/api/displays');
  assert.equal(request.method, 'POST');
  assert.deepEqual(JSON.parse(request.body), { width: 1440, height: 900, hiDPI: true, mirror: true });
  assert.equal(selectDisplay.mock.calls[0].arguments[0].id, 'virtual');
});

test('toolbar follows the native order and keeps browser controls', async () => {
  const html = await readFile(new URL('../../web/index.html', import.meta.url), 'utf8');
  const toolbar = html.match(/<nav id="toolbar"[^>]*>([\s\S]*?)<\/nav>/)[1];
  const controls = [...toolbar.matchAll(/<(?:button|div)\b[^>]*?\bid="([^"]+)"/g)].map(([, id]) => id);
  assert.deepEqual(controls, [
    'pinBarButton', 'displayButton', 'displaySwitcher', 'displaySwitcherItems',
    'displayMoreButton', 'qualityButton', 'sound', 'mouseButton', 'updateButton',
    'hudButton', 'full', 'reconnectButton', 'collapseButton',
  ]);
  assert.match(toolbar, /id="mouseButton" class="touch-only"/);
  assert.match(toolbar, /id="updateButton"[^>]+ hidden\b/);
});

test('stream preferences migrate legacy data saver and preserve explicit choices', () => {
  assert.deepEqual(migrateStreamPreferences({ dataSaver: true, fps: 120 }), {
    bitrateTier: '6', fps: 30, dataSaver: true,
  });
  assert.deepEqual(migrateStreamPreferences({ maxBitrate: 1 }), {
    bitrateTier: '6', fps: 30, dataSaver: true,
  });
  assert.deepEqual(migrateStreamPreferences({ bitrateTier: '12', fps: 90, dataSaver: true }), {
    bitrateTier: '12', fps: 90, dataSaver: false,
  });
  assert.deepEqual(migrateStreamPreferences({}), {
    bitrateTier: 'auto', fps: null, dataSaver: false,
  });
});

test('stream mode uses native bitrate tiers and caps the requested frame rate', () => {
  assert.deepEqual(availableFps(120, 120), [120, 90, 60, 30]);
  assert.deepEqual(availableFps(90, 120), [90, 60, 30]);
  assert.deepEqual(availableFps(120, 60), [60, 30]);
  assert.deepEqual(availableFps(30, 120), [60, 30]);
  assert.deepEqual(resolveStreamMode({}, 120, 120), { fps: 60, maxBitrateMbps: 40 });
  for (const [bitrateTier, maxBitrateMbps] of [['auto', 40], ['40', 40], ['20', 20], ['12', 12], ['6', 6]]) {
    assert.deepEqual(resolveStreamMode({ bitrateTier, fps: 120 }, 120, 90), { fps: 90, maxBitrateMbps });
  }
  assert.deepEqual(resolveStreamMode(migrateStreamPreferences({ dataSaver: true }), 120, 120), {
    fps: 30, maxBitrateMbps: 6,
  });
});

test('macOS resolution groups sort by dimensions and deduplicate within each scale group', () => {
  assert.deepEqual(groupDisplayModes([
    [1920, 1080, 1], [1920, 1080, 2], [2560, 1440, 1], [1920, 1200, 1],
    [1920, 1080, 3], [1920, 1080, 1], [3840, 2160, 2], [2560, 1440], null,
  ]), {
    standard: [
      { width: 2560, height: 1440, hiDPI: false },
      { width: 1920, height: 1200, hiDPI: false },
      { width: 1920, height: 1080, hiDPI: false },
    ],
    hiDPI: [
      { width: 3840, height: 2160, hiDPI: true },
      { width: 1920, height: 1080, hiDPI: true },
    ],
  });
  assert.deepEqual(groupDisplayModes(undefined), { standard: [], hiDPI: [] });
});

test('quality controls update the live stream and reconnect only for a codec change', async (t) => {
  function element(tag) {
    return {
      tag,
      children: [],
      options: [],
      dataset: {},
      isConnected: true,
      append(...children) { this.children.push(...children); },
      replaceChildren() { this.children = []; },
      add(option) { this.options.push(option); },
      querySelector(name) { return this.children.find((child) => child.tag === name); },
      setAttribute() {},
      addEventListener() {},
      show() { this.open = true; },
    };
  }
  const nodes = Object.fromEntries(
    ['panelContent', 'updateButton', 'displayButton', 'qualityButton'].map((id) => [id, element('div')]),
  );
  const globals = {
    document: { getElementById: (id) => nodes[id], createElement: element, addEventListener() {} },
    window: { RTCRtpReceiver: { getCapabilities: () => ({ codecs: [{ mimeType: 'video/H264' }] }) } },
    Option: class {
      constructor(text, value) {
        this.text = text;
        this.value = String(value);
      }
    },
  };
  for (const [name, value] of Object.entries(globals)) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, name);
    Object.defineProperty(globalThis, name, { value, configurable: true });
    t.after(() => {
      if (previous) Object.defineProperty(globalThis, name, previous);
      else delete globalThis[name];
    });
  }
  const fetch = t.mock.method(globalThis, 'fetch', async () => new Response('{}'));
  const connect = t.mock.fn();
  const prefs = { codec: 'auto', ...migrateStreamPreferences({}) };
  const session = { id: 'live/session' };
  const panels = installPanels({
    panel: element('dialog'),
    getPrefs: () => prefs,
    getDisplay: () => ({}),
    getHost: () => ({ platform: 'macos', codecs: ['H265', 'H264'] }),
    getCurrent: () => session,
    getLatestRtcStats: () => new Map([
      ['inbound', { type: 'inbound-rtp', kind: 'video', codecId: 'codec' }],
      ['codec', { mimeType: 'video/H264' }],
    ]),
    streamMode: (p) => resolveStreamMode(p, 120, 90),
    getAvailableFps: () => availableFps(120, 90),
    input: { releaseAll() {} },
    codecName,
    connect,
    save() {},
    refreshBadges() {},
    clearHideTimer() {},
  });
  nodes.qualityButton.onclick();
  const [bitrate, fps, codec] = nodes.panelContent.children
    .map((row) => row.querySelector('select')).filter(Boolean);
  assert.deepEqual(bitrate.options.map(({ value }) => value), ['auto', '40', '20', '12', '6']);
  assert.deepEqual(fps.options.map(({ value, disabled }) => [value, disabled]), [
    ['120', true], ['90', false], ['60', false], ['30', false],
  ]);
  assert.deepEqual(codec.options.map(({ value }) => value), ['auto', 'H264']);
  assert.match(codec.options[0].text, /H264/);

  panels.setDataSaver(true);
  assert.equal(bitrate.value, '6');
  assert.equal(fps.value, '30');
  assert.equal(prefs.dataSaver, true);
  bitrate.value = '20';
  bitrate.onchange();
  fps.value = '90';
  fps.onchange();
  assert.equal(prefs.dataSaver, false);
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepEqual(fetch.mock.calls.map(({ arguments: [path, request] }) => [
    path, request.method, JSON.parse(request.body),
  ]), [
    ['/api/sessions/live%2Fsession/stream', 'POST', { fps: 30, maxBitrateMbps: 6, updateBitrate: true }],
    ['/api/sessions/live%2Fsession/stream', 'POST', { fps: 30, maxBitrateMbps: 20, updateBitrate: true }],
    ['/api/sessions/live%2Fsession/stream', 'POST', { fps: 90, maxBitrateMbps: 20, updateBitrate: true }],
  ]);
  assert.equal(connect.mock.callCount(), 0);
  codec.value = 'H264';
  codec.onchange();
  assert.equal(prefs.codec, 'H264');
  assert.equal(connect.mock.callCount(), 1);
});
