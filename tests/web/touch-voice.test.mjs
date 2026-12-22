import assert from 'node:assert/strict';
import test from 'node:test';
import { installInput } from '../../web/input.js';
import { inputSender } from '../../web/input-sender.js';
import { installMobileUI } from '../../web/mobile-ui.js';
import { installClipboard } from '../../web/transfer-clipboard.js';

function fire(target, type, props = {}) {
  const event = Object.assign(new Event(type, { cancelable: true }), props);
  target.dispatchEvent(event);
  return event;
}

function setup(t, mode = 'trackpad') {
  const window = new EventTarget();
  const document = new EventTarget();
  document.getElementById = () => null;
  const stage = new EventTarget();
  const softKeyboard = new EventTarget();
  softKeyboard.value = 'keyboard';
  document.activeElement = stage;
  stage.focus = () => { document.activeElement = stage; };
  const frames = new Map();
  let frameId = 0;
  let now = 1000;
  const globals = {
    window,
    document,
    requestAnimationFrame: (fn) => { frames.set(++frameId, fn); return frameId; },
    cancelAnimationFrame: (id) => frames.delete(id),
  };
  for (const [name, value] of Object.entries(globals)) {
    const previous = Object.getOwnPropertyDescriptor(globalThis, name);
    Object.defineProperty(globalThis, name, { value, configurable: true });
    t.after(() => {
      if (previous) Object.defineProperty(globalThis, name, previous);
      else delete globalThis[name];
    });
  }
  t.mock.method(performance, 'now', () => now);
  const bounds = { left: 0, top: 0, right: 500, bottom: 400, width: 500, height: 400 };
  const zoom = { frame: bounds, viewport: bounds, scale: 1, panBy: t.mock.fn(), zoomAt: t.mock.fn() };
  const classes = new Set();
  const touchCursor = {
    style: {},
    classList: { add: (name) => classes.add(name), remove: (name) => classes.delete(name) },
  };
  const wire = [];
  const sender = inputSender({ readyState: 'open', bufferedAmount: 0, send: (packet) => wire.push(
    typeof packet === 'string' ? JSON.parse(packet) : new Uint8Array(packet.slice(0)),
  ) });
  t.after(sender.cancelPending);
  const events = [];
  const input = installInput({
    stage, zoom, touchViewer: true, touchCursor, softKeyboard, mode: () => mode,
    send(event) { events.push(event); return sender(event); },
  });
  return {
    window, document, stage, input, events, wire, classes, softKeyboard, zoom, frames,
    advance: (ms) => { now += ms; },
    tick() {
      now += 16;
      const pending = [...frames.values()];
      frames.clear();
      pending.forEach((fn) => fn(now));
    },
    touch(type, ...points) {
      const event = { targetTouches: points.map(([clientX, clientY]) => ({ clientX, clientY })) };
      fire(window, 'touch' + type, event);
      fire(stage, 'touch' + type, event);
    },
  };
}

test('Trackpad taps count to two and a tap-and-drag forces a single-click JSON down and up', (t) => {
  const ctx = setup(t);
  const tap = () => {
    ctx.touch('start', [20, 40]);
    ctx.touch('end');
  };
  const clicks = () => ctx.wire.filter((packet) => packet.type === 'pointer');
  tap();
  ctx.advance(200);
  tap();
  assert.deepEqual(clicks().map((packet) => packet.clickCount), [1, 1, 2, 2]);

  ctx.advance(350);
  tap();
  ctx.advance(100);
  ctx.touch('start', [20, 40]);
  ctx.touch('move', [22, 40]);
  assert.equal(clicks().length, 6);
  ctx.touch('move', [23, 40]);
  assert.equal(ctx.events.findLast((event) => event.action === 'down').forceSingleClick, true);
  assert.equal(ctx.classes.has('pressed'), true);
  assert.equal(ctx.events.at(-1).buttons, 1);
  ctx.touch('end');
  assert.equal(ctx.classes.has('pressed'), false);
  assert.deepEqual(clicks().slice(-2).map(({ action, clickCount }) => [action, clickCount]), [['down', 1], ['up', 1]]);
  assert.ok(clicks().every((packet, index, list) => !index || packet.seq > list[index - 1].seq));
});

test('Trackpad movement without a preceding tap never starts a drag', (t) => {
  const ctx = setup(t);
  t.mock.timers.enable({ apis: ['setTimeout'] });
  ctx.touch('start', [10, 10]);
  t.mock.timers.tick(500);
  ctx.touch('move', [24, 30]);
  ctx.touch('end');
  assert.ok(ctx.events.every((event) => event.action === 'move' && event.buttons === 0));
  assert.ok(ctx.events.at(-1).x > 0.5);
});

test('Trackpad right-click, pinch and three-finger pan do not start momentum or middle-click', (t) => {
  const ctx = setup(t);
  ctx.touch('start', [40, 40], [80, 40]);
  ctx.touch('end');
  assert.deepEqual(ctx.events.map(({ action, button }) => [action, button]), [['down', 2], ['up', 2]]);
  ctx.touch('start', [40, 40], [80, 40]);
  ctx.touch('move', [20, 40], [100, 40]);
  ctx.touch('end');
  assert.equal(ctx.zoom.zoomAt.mock.callCount(), 1);
  ctx.touch('start', [40, 40], [80, 40], [120, 40]);
  ctx.touch('end');
  ctx.touch('start', [40, 40], [80, 40], [120, 40]);
  ctx.touch('move', [40, 55], [80, 55], [120, 55]);
  ctx.touch('end');
  assert.equal(ctx.zoom.panBy.mock.callCount(), 1);
  assert.equal(ctx.frames.size, 0);
  assert.equal(ctx.events.filter((event) => event.action === 'down').length, 1);
});

test('Trackpad scroll momentum decays and cancels on touchstart, touchcancel and releaseAll', (t) => {
  const ctx = setup(t);
  const swipe = (pause = 0) => {
    ctx.touch('start', [40, 40], [80, 40]);
    ctx.advance(20);
    ctx.touch('move', [40, 60], [80, 60]);
    ctx.advance(20);
    ctx.touch('move', [40, 75], [80, 75]);
    ctx.advance(pause);
    ctx.touch('end');
  };
  swipe();
  assert.equal(ctx.events.at(-1).dy, -15);
  ctx.tick();
  const first = ctx.events.at(-1).dy;
  ctx.tick();
  assert.ok(first < ctx.events.at(-1).dy && ctx.events.at(-1).dy < 0);
  for (let i = 0; i < 80 && ctx.frames.size; i++) ctx.tick();
  assert.equal(ctx.frames.size, 0);

  swipe();
  fire(ctx.window, 'touchstart');
  assert.equal(ctx.frames.size, 0);
  swipe();
  ctx.touch('cancel');
  assert.equal(ctx.frames.size, 0);
  swipe();
  ctx.input.releaseAll();
  assert.equal(ctx.frames.size, 0);
  swipe(81);
  assert.equal(ctx.frames.size, 0);
});

test('Direct mode keeps absolute drag and scroll without inertia', (t) => {
  const ctx = setup(t, 'direct');
  ctx.touch('start', [100, 100]);
  ctx.touch('move', [120, 120]);
  ctx.touch('end');
  assert.deepEqual(ctx.events.map(({ action }) => action), ['down', 'move', 'up']);
  assert.ok(ctx.events[1].x < 0.25);
  assert.equal(ctx.wire[0][0], 2);
  ctx.touch('start', [40, 40], [80, 40]);
  ctx.touch('move', [40, 65], [80, 65]);
  ctx.touch('end');
  assert.equal(ctx.events.at(-1).dy, -25);
  assert.equal(ctx.frames.size, 0);
});

test('sendText preserves the soft keyboard, chunks UTF-16 and releases modifiers before Enter', (t) => {
  const ctx = setup(t);
  ctx.input.toggleModifier('ShiftLeft');
  const text = 'a'.repeat(1023) + '😀' + 'b'.repeat(1023);
  ctx.input.sendText(text, { enter: true });
  const chunks = ctx.events.filter((event) => event.type === 'text').map((event) => event.text);
  assert.deepEqual(chunks.map((chunk) => chunk.length), [1023, 1024, 1]);
  assert.equal(chunks.join(''), text);
  assert.equal(ctx.softKeyboard.value, 'keyboard');
  assert.equal(ctx.input.hasModifier('ShiftLeft'), false);
  assert.deepEqual(ctx.events.slice(-3).map(({ action, code }) => [action, code]), [
    ['up', 'ShiftLeft'], ['down', 'Enter'], ['up', 'Enter'],
  ]);
});

function setupVoice(t) {
  const ctx = setup(t);
  t.mock.timers.enable({ apis: ['setTimeout'] });
  const { document, window, stage, softKeyboard, input, zoom } = ctx;
  class Element extends EventTarget {
    children = [];
    dataset = {};
    attributes = new Map();
    style = new Map();
    hidden = false;
    value = '';

    constructor() {
      super();
      this.style.setProperty = this.style.set.bind(this.style);
      this.addEventListener('click', (event) => this.onclick?.(event));
    }

    get firstElementChild() { return this.children[0]; }
    append(...children) { this.children.push(...children); }
    cloneNode() { return new Element(); }
    setAttribute(name, value) { this.attributes.set(name, value); }
    querySelectorAll(selector) {
      return this.children.filter((child) => selector === '.' + child.className);
    }
    querySelector(selector) { return this.querySelectorAll(selector)[0] ?? null; }
    contains(node) {
      return this === node || this.children.some((child) => child.contains(node));
    }
    focus() {
      if (document.activeElement === this) return;
      const previous = document.activeElement;
      document.activeElement = this;
      fire(previous, 'blur', { relatedTarget: this });
      fire(this, 'focus', { relatedTarget: previous });
    }
    blur() {
      if (document.activeElement !== this) return;
      document.activeElement = document.body;
      fire(this, 'blur', { relatedTarget: null });
    }
  }

  const elements = Object.fromEntries([
    'dockActions', 'dockKeyboard', 'dockVoice', 'dockBackspace', 'mouseButton', 'keyBar', 'voiceDraftBar',
    'voiceDraftInput', 'voiceDraftClear', 'voiceDraftSend', 'voiceDraftSendEnter', 'voiceDraftClose',
  ].map((id) => [id, new Element()]));
  const { dockActions, dockVoice, dockBackspace, keyBar, voiceDraftBar, voiceDraftInput } = elements;
  dockActions.append(elements.dockKeyboard, dockVoice, dockBackspace, elements.mouseButton);
  dockVoice.append(new Element());
  voiceDraftBar.append(voiceDraftInput, elements.voiceDraftClear, elements.voiceDraftSend,
    elements.voiceDraftSendEnter, elements.voiceDraftClose);
  voiceDraftInput.closest = (selector) => selector === '#keyBar, #voiceDraftBar' ? voiceDraftBar : null;
  dockActions.hidden = keyBar.hidden = voiceDraftBar.hidden = true;
  document.body = new Element();
  document.getElementById = (id) => id === 'softKeyboard' ? softKeyboard : elements[id] ?? null;
  document.createElement = () => new Element();
  softKeyboard.focus = Element.prototype.focus;
  softKeyboard.blur = Element.prototype.blur;
  const sendText = t.mock.method(input, 'sendText');
  const closePanel = t.mock.fn();
  const restoreStageFocus = t.mock.fn(() => stage.focus());
  zoom.setKeyboardInset = t.mock.fn();
  window.innerHeight = 800;
  window.innerWidth = 400;
  window.visualViewport = Object.assign(new EventTarget(), { height: 800, offsetTop: 0 });
  window.scrollX = 4;
  window.scrollY = 10;
  window.scrollTo = t.mock.fn();
  const { refreshTouchMode } = installMobileUI({
    touchViewer: true, input, zoom, getHost: () => ({ platform: 'macos' }),
    getPrefs: () => ({ touch: 'trackpad' }), closePanel, restoreStageFocus,
  });
  refreshTouchMode();
  return { ...ctx, ...elements, refreshTouchMode, sendText, closePanel, restoreStageFocus };
}

test('Dock voice uses native click and opens and focuses the draft synchronously', (t) => {
  const ctx = setupVoice(t);
  assert.equal(ctx.dockActions.hidden, false);
  assert.equal(fire(ctx.dockVoice, 'pointerdown').defaultPrevented, false);
  assert.equal(fire(ctx.dockVoice, 'pointerup').defaultPrevented, false);
  assert.equal(ctx.voiceDraftBar.hidden, true);
  fire(ctx.dockVoice, 'click');
  assert.equal(ctx.closePanel.mock.callCount(), 1);
  assert.equal(ctx.keyBar.hidden, true);
  assert.equal(ctx.voiceDraftBar.hidden, false);
  assert.equal(ctx.dockActions.hidden, true);
  assert.equal(ctx.document.activeElement, ctx.voiceDraftInput);
  ctx.refreshTouchMode();
  assert.equal(ctx.dockActions.hidden, true);
});

test('Dock backspace taps on pointerdown without double-firing on click and repeats on hold', (t) => {
  const ctx = setupVoice(t);
  const keyTap = t.mock.method(ctx.input, 'keyTap');

  assert.equal(fire(ctx.dockBackspace, 'pointerdown', { button: 0 }).defaultPrevented, true);
  assert.equal(keyTap.mock.callCount(), 1);
  assert.deepEqual(keyTap.mock.calls[0].arguments, ['Backspace']);

  t.mock.timers.tick(380);
  t.mock.timers.tick(65);
  t.mock.timers.tick(65);
  assert.equal(keyTap.mock.callCount(), 4);
  fire(ctx.dockBackspace, 'pointerup');
  const countAfterUp = keyTap.mock.callCount();

  t.mock.timers.tick(200);
  assert.equal(keyTap.mock.callCount(), countAfterUp);

  fire(ctx.dockBackspace, 'click');
  assert.equal(keyTap.mock.callCount(), countAfterUp);

  fire(ctx.dockBackspace, 'click');
  assert.equal(keyTap.mock.callCount(), countAfterUp + 1);
  assert.deepEqual(keyTap.mock.calls.at(-1).arguments, ['Backspace']);
});

test('Key bar mic switches from the soft keyboard to the focused draft', (t) => {
  const ctx = setupVoice(t);
  fire(ctx.dockKeyboard, 'click');
  assert.equal(ctx.keyBar.hidden, false);
  assert.equal(ctx.document.activeElement, ctx.softKeyboard);
  const toggle = ctx.keyBar.querySelector('.keyBarRow').querySelector('.draftToggle');
  const press = { isPrimary: true, button: 0, pointerId: 1 };
  assert.equal(fire(toggle, 'pointerdown', press).defaultPrevented, false);
  assert.equal(fire(toggle, 'mousedown').defaultPrevented, false);
  ctx.softKeyboard.blur();
  t.mock.timers.tick(300);
  assert.equal(ctx.keyBar.hidden, false);
  fire(ctx.window, 'pointerup', press);
  fire(toggle, 'click');
  assert.equal(ctx.keyBar.hidden, true);
  assert.equal(ctx.input.isSoftKeyboardOpen(), false);
  assert.equal(ctx.voiceDraftBar.hidden, false);
  assert.equal(ctx.document.activeElement, ctx.voiceDraftInput);
  t.mock.timers.tick(300);
  assert.equal(ctx.document.activeElement, ctx.voiceDraftInput);
  assert.equal(ctx.voiceDraftBar.hidden, false);
});

test('Canceling a mic press lets the unfocused key bar dismiss', (t) => {
  const ctx = setupVoice(t);
  fire(ctx.dockKeyboard, 'click');
  const toggle = ctx.keyBar.querySelector('.keyBarRow').querySelector('.draftToggle');
  const press = { isPrimary: true, button: 0, pointerId: 1 };
  fire(toggle, 'pointerdown', press);
  ctx.softKeyboard.blur();
  t.mock.timers.tick(300);
  assert.equal(ctx.keyBar.hidden, false);

  fire(ctx.window, 'pointercancel', press);
  t.mock.timers.tick(0);
  assert.equal(ctx.keyBar.hidden, true);
  assert.equal(ctx.voiceDraftBar.hidden, true);
  assert.equal(ctx.dockActions.hidden, false);
});

test('Viewport changes and blur keep the draft open until Close restores the dock', (t) => {
  const ctx = setupVoice(t);
  fire(ctx.dockVoice, 'click');
  ctx.voiceDraftInput.value = 'Unsent draft';
  const { visualViewport } = ctx.window;
  visualViewport.height = 480;
  fire(visualViewport, 'resize');
  assert.equal(ctx.voiceDraftBar.style.get('--voice-kb-offset'), '320px');
  visualViewport.offsetTop = 25;
  fire(visualViewport, 'scroll');
  assert.equal(ctx.voiceDraftBar.style.get('--voice-kb-offset'), '295px');
  ctx.voiceDraftInput.blur();
  visualViewport.height = 800;
  visualViewport.offsetTop = 0;
  fire(visualViewport, 'resize');
  t.mock.timers.tick(300);
  assert.equal(ctx.voiceDraftBar.style.get('--voice-kb-offset'), 'env(safe-area-inset-bottom, 0px)');
  assert.equal(ctx.voiceDraftBar.hidden, false);
  assert.equal(ctx.dockActions.hidden, true);
  assert.equal(ctx.voiceDraftInput.value, 'Unsent draft');
  assert.equal(ctx.window.scrollTo.mock.callCount(), 0);
  assert.equal(ctx.zoom.setKeyboardInset.mock.callCount(), 0);

  ctx.voiceDraftInput.focus();
  fire(ctx.voiceDraftClose, 'click');
  assert.equal(ctx.voiceDraftBar.hidden, true);
  assert.equal(ctx.dockActions.hidden, false);
  assert.deepEqual(ctx.zoom.setKeyboardInset.mock.calls.map(({ arguments: args }) => args), [[0]]);
  assert.equal(ctx.restoreStageFocus.mock.callCount(), 1);
  assert.equal(ctx.document.activeElement, ctx.stage);
});

test('Clear keeps the draft focused and both send actions close it and restore the dock', (t) => {
  const ctx = setupVoice(t);
  for (const [button, value] of [
    [ctx.voiceDraftSend, ''],
    [ctx.voiceDraftClear, 'Discard this'],
    [ctx.voiceDraftSend, '  Native text  '],
    [ctx.voiceDraftSendEnter, 'Line ending'],
    [ctx.voiceDraftSendEnter, ''],
  ]) {
    fire(ctx.dockVoice, 'click');
    ctx.voiceDraftInput.value = value;
    fire(ctx.voiceDraftInput, 'input');
    assert.equal(ctx.voiceDraftInput.style.height, undefined);
    assert.equal(fire(button, 'pointerdown').defaultPrevented, true);
    fire(button, 'click');
    assert.equal(ctx.voiceDraftInput.value, '');
    const isClear = button === ctx.voiceDraftClear;
    assert.equal(ctx.voiceDraftBar.hidden, !isClear);
    assert.equal(ctx.dockActions.hidden, isClear);
    assert.equal(ctx.document.activeElement, isClear ? ctx.voiceDraftInput : ctx.stage);
  }
  assert.deepEqual(ctx.sendText.mock.calls.map(({ arguments: args }) => args), [
    ['  Native text  ', { enter: false }],
    ['Line ending', { enter: true }],
    ['', { enter: true }],
  ]);
  assert.deepEqual(ctx.restoreStageFocus.mock.calls.map(({ arguments: args }) => args), [
    [ctx.voiceDraftSend], [ctx.voiceDraftSend], [ctx.voiceDraftSendEnter], [ctx.voiceDraftSendEnter],
  ]);
  assert.deepEqual(ctx.zoom.setKeyboardInset.mock.calls.map(({ arguments: args }) => args), [
    [0], [0], [0], [0],
  ]);
});

test('Touching the stage forwards pointer input without changing focus while the draft is open', (t) => {
  const ctx = setupVoice(t);
  const stageFocus = t.mock.method(ctx.stage, 'focus');
  fire(ctx.dockVoice, 'click');
  const beforeTouch = ctx.events.length;
  ctx.touch('start', [20, 40]);
  ctx.touch('end');
  assert.equal(ctx.document.activeElement, ctx.voiceDraftInput);
  assert.deepEqual(ctx.events.slice(beforeTouch).map(({ action }) => action), ['move', 'down', 'up']);

  ctx.voiceDraftInput.blur();
  ctx.advance(500);
  ctx.touch('start', [20, 40]);
  ctx.touch('end');
  assert.equal(ctx.document.activeElement, ctx.document.body);
  assert.equal(ctx.voiceDraftBar.hidden, false);
  assert.equal(stageFocus.mock.callCount(), 0);
  assert.deepEqual(ctx.events.slice(beforeTouch + 3).map(({ action }) => action), ['move', 'down', 'up']);
});

for (const clipboardAvailable of [true, false]) {
  test(`Copy toasts require a fresh remote copy action when clipboard writes ${clipboardAvailable ? 'fail' : 'are unavailable'}`, async (t) => {
    const ctx = setup(t);
    t.mock.timers.enable({ apis: ['setTimeout'] });
    const writeText = t.mock.fn(async () => { throw new Error('Clipboard access denied'); });
    t.mock.getter(globalThis, 'navigator', () => ({ clipboard: clipboardAvailable ? { writeText } : undefined }));
    ctx.document.hasFocus = () => true;
    const showTransferToast = t.mock.fn();
    const clipboard = installClipboard({
      getCurrent: () => ({ id: 'session' }),
      getHostName: () => 'Test Mac',
      showTransferToast,
      hideTransferToast: t.mock.fn(),
    });
    const receiveText = async (text) => {
      await clipboard.handleRemoteMessage({ type: 'clipboard-text', text });
      t.mock.timers.tick(25);
      await new Promise((resolve) => setImmediate(resolve));
    };
    const toastLabels = () => showTransferToast.mock.calls.map(({ arguments: [label] }) => label);

    await receiveText('Background text');
    assert.deepEqual(toastLabels(), []);
    assert.equal(writeText.mock.callCount(), clipboardAvailable ? 1 : 0);

    clipboard.noteRemoteClipboardAction();
    await receiveText('First copy');
    assert.deepEqual(toastLabels(), ['Copied on Test Mac']);
    await receiveText('First copy');
    await receiveText('More background text');
    assert.deepEqual(toastLabels(), ['Copied on Test Mac']);

    clipboard.noteRemoteClipboardAction();
    await receiveText('First copy');
    assert.deepEqual(toastLabels(), ['Copied on Test Mac']);

    clipboard.noteRemoteClipboardAction();
    await receiveText('Second copy');
    assert.deepEqual(toastLabels(), ['Copied on Test Mac', 'Copied on Test Mac']);

    clipboard.noteRemoteClipboardAction();
    ctx.advance(3001);
    await receiveText('Late text');
    assert.equal(showTransferToast.mock.callCount(), 2);
  });
}
