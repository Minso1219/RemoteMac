const TAP_WINDOW_MS = 280;
const SCROLL_PAUSE_MS = 80;
const clamp = (n) => Math.max(0, Math.min(1, n));

export function trackpadGain(frameWidth, stepPx) {
  if (!Number.isFinite(frameWidth) || !Number.isFinite(stepPx)) return 1;
  const maxGain = 1 + 0.45 * clamp((frameWidth - 450) / 650);
  return 1 + (maxGain - 1) * clamp((stepPx - 3) / 9);
}

export function installTouchInput({
  stage,
  zoom,
  touchViewer,
  touchCursor,
  softKeyboard,
  mode,
  state,
  modifiers,
  pointAt,
  pointer,
  send,
  transmit,
  emitKey,
  enqueue,
  paste,
  keyTap,
  clearLatched,
  consumeLatched,
  releaseLatchedCodes,
  onBeforePaste,
  onRemoteClipboardAction,
}) {
  const { latched } = state;
  const statsHud = document.getElementById('statsHud');
  let hudRect = null;
  const invalidateHudRect = () => { hudRect = null; };
  if (statsHud) {
    window.addEventListener('resize', invalidateHudRect, { passive: true });
    window.visualViewport?.addEventListener('resize', invalidateHudRect, { passive: true });
    new MutationObserver(invalidateHudRect).observe(statsHud, {
      attributes: true,
      attributeFilter: ['hidden'],
      childList: true,
      subtree: true,
      characterData: true,
    });
  }

  function updateHudAvoidance(cx, cy) {
    if (!statsHud || statsHud.hidden) return;
    if (!hudRect) hudRect = statsHud.getBoundingClientRect();
    const pad = 12;
    const near =
      cx >= hudRect.left - pad &&
      cx <= hudRect.right + pad &&
      cy >= hudRect.top - pad &&
      cy <= hudRect.bottom + pad;
    statsHud.classList.toggle('cursor-near', near);
  }

  let clickPulseTimer = null;
  let hardwarePointer = false;
  function onHardwarePointer(event) {
    if (event.pointerType === 'mouse' && !hardwarePointer) {
      hardwarePointer = true;
      renderCursor();
    }
  }
  if (touchViewer) {
    window.addEventListener('pointermove', onHardwarePointer, { passive: true });
    window.addEventListener('pointerdown', onHardwarePointer, { passive: true });
  }
  function renderCursor() {
    if (!touchCursor) return;
    const { frame, viewport } = zoom;
    const visible = Boolean(touchViewer && !hardwarePointer && mode() !== 'direct' && frame && viewport);
    touchCursor.hidden = !visible;
    if (!visible) {
      if (touchViewer) statsHud?.classList.remove('cursor-near');
      return;
    }
    const x = frame.left - viewport.left + state.pos.x * frame.width;
    const y = frame.top - viewport.top + state.pos.y * frame.height;
    const z = zoom.scale || 1;
    const cursorScale = 0.42 + 0.58 * Math.min(1, Math.max(0, (z - 1) / 2));
    touchCursor.style.transform =
      'translate3d(' + x.toFixed(1) + 'px,' + y.toFixed(1) + 'px,0) scale(' + cursorScale.toFixed(3) + ')';
    updateHudAvoidance(viewport.left + x, viewport.top + y);
    if (state.buttons !== 0) {
      clearTimeout(clickPulseTimer);
      clickPulseTimer = null;
      touchCursor.classList.add('pressed');
    } else if (!clickPulseTimer) {
      touchCursor.classList.remove('pressed');
    }
  }

  function pulseCursorClick() {
    if (!touchCursor || touchCursor.hidden) return;
    clearTimeout(clickPulseTimer);
    touchCursor.classList.add('pressed');
    clickPulseTimer = setTimeout(() => {
      clickPulseTimer = null;
      if (state.buttons === 0) touchCursor.classList.remove('pressed');
    }, 95);
  }
  if (touchViewer && 'onChange' in zoom) zoom.onChange = renderCursor;

  let gesture;
  let lastTapAt = -Infinity;
  let momentumFrame = 0;

  function cancelMomentum() {
    if (momentumFrame) cancelAnimationFrame(momentumFrame);
    momentumFrame = 0;
  }

  function scroll(dx, dy) {
    send({ type: 'wheel', ...state.pos, dx, dy, modifiers: modifiers() });
  }

  function startMomentum({ scrollAt, vx = 0, vy = 0 }) {
    let last = performance.now();
    if (last - scrollAt > SCROLL_PAUSE_MS) return;
    const tick = (now) => {
      momentumFrame = 0;
      if (mode() === 'direct' || !zoom.frame || Math.hypot(vx, vy) < 0.02) return;
      const dt = Math.max(0, now - last);
      last = now;
      const decay = Math.exp(-dt / 120);
      const distance = 120 * (1 - decay);
      if (distance) scroll(vx * distance, vy * distance);
      vx *= decay;
      vy *= decay;
      momentumFrame = requestAnimationFrame(tick);
    };
    momentumFrame = requestAnimationFrame(tick);
  }

  if (touchViewer) {
    window.addEventListener('touchstart', cancelMomentum, { capture: true, passive: true });
    window.addEventListener('touchcancel', cancelMomentum, { capture: true, passive: true });
  }
  function clampCursorToViewport() {
    const { frame, viewport } = zoom;
    if (!frame || !viewport) return;
    const left = Math.max(0, (viewport.left - frame.left) / frame.width);
    const right = Math.min(1, (viewport.right - frame.left) / frame.width);
    const top = Math.max(0, (viewport.top - frame.top) / frame.height);
    const bottom = Math.min(1, (viewport.bottom - frame.top) / frame.height);
    state.pos = {
      x: Math.max(left, Math.min(right, state.pos.x)),
      y: Math.max(top, Math.min(bottom, state.pos.y)),
    };
    renderCursor();
  }

  function moveTrackpad(dx, dy) {
    const { frame, viewport } = zoom;
    if (!frame || !viewport) return;
    const g = trackpadGain(frame.width, Math.hypot(dx, dy));
    state.pos = {
      x: clamp(state.pos.x + (dx * g) / frame.width),
      y: clamp(state.pos.y + (dy * g) / frame.height),
    };
    if (zoom.isZoomed && (dx || dy)) {
      const sx = frame.left + frame.width * state.pos.x;
      const sy = frame.top + frame.height * state.pos.y;
      const margin = Math.min(32, viewport.width * 0.12, viewport.height * 0.12);
      let panX = 0,
        panY = 0;
      if (sx < viewport.left + margin) panX = viewport.left + margin - sx;
      else if (sx > viewport.right - margin) panX = viewport.right - margin - sx;
      if (sy < viewport.top + margin) panY = viewport.top + margin - sy;
      else if (sy > viewport.bottom - margin) panY = viewport.bottom - margin - sy;
      if (panX || panY) zoom.panBy(panX, panY);
    }
    renderCursor();
  }

  function center(touches) {
    let x = 0,
      y = 0;
    for (const t of touches) {
      x += t.clientX;
      y += t.clientY;
    }
    return { x: x / touches.length, y: y / touches.length };
  }

  function span(touches) {
    return Math.hypot(
      touches[1].clientX - touches[0].clientX,
      touches[1].clientY - touches[0].clientY,
    );
  }

  function endDrag() {
    if (gesture?.drag) pointer('up', 0, modifiers());
  }

  stage.addEventListener(
    'touchstart',
    (event) => {
      if (!touchViewer || !zoom.frame) return;
      if (hardwarePointer) {
        hardwarePointer = false;
        renderCursor();
      }
      if (event.cancelable) event.preventDefault();
      endDrag();
      const touches = event.targetTouches;
      const count = touches.length;
      if (!count) return;
      const p = center(touches);
      const trackpad = mode() !== 'direct';
      const direct = !trackpad && !state.buttons;
      const active = document.activeElement;
      const voiceDraftBar = document.getElementById('voiceDraftBar');
      if (
        active !== softKeyboard &&
        !active?.closest?.('#keyBar, #voiceDraftBar') &&
        (!voiceDraftBar || voiceDraftBar.hidden)
      ) {
        stage.focus({ preventScroll: true });
      }
      const now = performance.now();
      const repeatedTap = trackpad && count === 1 && !state.buttons && now - lastTapAt <= TAP_WINDOW_MS;
      lastTapAt = -Infinity;
      gesture = { count, last: p, start: p, direct, trackpad, repeatedTap, moved: false, drag: false, scrollAt: now };
      if (count >= 3) {
        gesture.kind = 'pan';
      } else if (count === 2) {
        gesture.kind = 'pair';
        gesture.span = span(touches);
        gesture.startSpan = gesture.span;
        gesture.target = direct ? pointAt(p.x, p.y) : state.pos;
        if (gesture.target) state.pos = gesture.target;
      } else if (direct) {
        const target = pointAt(p.x, p.y);
        if (target) state.pos = target;
        else gesture = null;
      } else {
        moveTrackpad(0, 0);
        pointer('move', 0, modifiers());
      }
    },
    { passive: false },
  );

  stage.addEventListener(
    'touchmove',
    (event) => {
      if (!gesture || !zoom.frame) return;
      if (event.cancelable) event.preventDefault();
      const g = gesture;
      const touches = event.targetTouches;
      if (touches.length !== g.count) return;
      const p = center(touches);
      const dx = p.x - g.last.x,
        dy = p.y - g.last.y;
      const travel = Math.hypot(dx, dy);
      if (g.count === 2) {
        const distance = span(touches);
        if (g.kind === 'pair') {
          const totalSpread = Math.abs(distance - g.startSpan);
          const totalTravel = Math.hypot(p.x - g.start.x, p.y - g.start.y);
          if (Math.max(totalSpread, totalTravel) < 12) return;
          // Lock once using cumulative motion: spread zooms, parallel motion scrolls.
          g.kind = totalSpread >= totalTravel * 0.7 && totalSpread >= 10 ? 'pinch' : 'scroll';
        }
        if (g.kind === 'pinch') {
          if (g.span > 0) zoom.zoomAt((zoom.scale * distance) / g.span, g.last, p);
          if (!g.direct) {
            clampCursorToViewport();
          }
        } else if (g.target) {
          scroll(-dx, -dy);
          if (g.trackpad && travel) {
            const now = performance.now();
            const dt = Math.max(8, now - g.scrollAt);
            const alpha = g.vx === undefined || dt > SCROLL_PAUSE_MS ? 1 : 0.35;
            const sampleMs = Math.min(dt, SCROLL_PAUSE_MS);
            g.vx = (1 - alpha) * (g.vx ?? 0) - alpha * dx / sampleMs;
            g.vy = (1 - alpha) * (g.vy ?? 0) - alpha * dy / sampleMs;
            g.scrollAt = now;
          }
        }
        g.span = distance;
      } else {
        if (!g.moved && travel < 3) return;
        if (g.kind === 'pan') {
          zoom.panBy(dx, dy);
        } else {
          if (g.direct) {
            if (!g.drag) pointer('down', 0, modifiers());
            g.drag = true;
            state.pos = pointAt(p.x, p.y, true);
          } else {
            if (!g.moved && g.repeatedTap) {
              g.drag = true;
              pointer('down', 0, modifiers(), 1, { forceSingleClick: true });
            }
            moveTrackpad(dx, dy);
          }
          pointer('move', 0, modifiers());
        }
      }
      g.moved = true;
      g.last = p;
    },
    { passive: false },
  );

  stage.addEventListener(
    'touchend',
    (event) => {
      const g = gesture;
      if (!g) return;
      if (event.cancelable) event.preventDefault();
      if (event.targetTouches.length) return;
      if (g.drag) endDrag();
      else if (g.kind === 'pinch' || g.kind === 'pan') {
        if (!g.direct) {
          clampCursorToViewport();
          pointer('move', 0, modifiers());
        }
      } else if (g.kind === 'scroll' && g.trackpad) {
        startMomentum(g);
      } else if (!g.moved && (g.count === 1 || g.target)) {
        const button = g.count === 2 ? 2 : 0;
        pulseCursorClick();
        if (g.trackpad && g.count === 1) {
          const count = g.repeatedTap ? 2 : 1;
          pointer('down', button, modifiers(), count, { explicitClickCount: true });
          pointer('up', button, modifiers(), count);
          lastTapAt = g.repeatedTap ? -Infinity : performance.now();
        } else {
          pointer('down', button, modifiers());
          pointer('up', button, modifiers());
        }
      }
      gesture = null;
    },
    { passive: false },
  );

  function cancelGesture(release = true) {
    cancelMomentum();
    if (release) endDrag();
    lastTapAt = -Infinity;
    gesture = null;
  }
  stage.addEventListener('touchcancel', () => cancelGesture());

  // Zero-width space sentinel for soft-keyboard backspace detection.
  const spacer = '\u200b';
  let compositionTimer = 0;
  let compositionCancelled = false;
  function resetField() {
    softKeyboard.value = spacer;
    if (typeof softKeyboard.setSelectionRange === 'function') {
      softKeyboard.setSelectionRange(1, 1);
    }
  }
  function cancelSoftKeyboard() {
    compositionCancelled = true;
    if (compositionTimer) {
      clearTimeout(compositionTimer);
      compositionTimer = 0;
    }
    if (softKeyboard) resetField();
  }
  function sendText(text, { enter = false } = {}) {
    let chunk = '';
    for (const character of text) {
      if (chunk.length + character.length > 1024) {
        send({ type: 'text', text: chunk });
        chunk = '';
      }
      chunk += character;
    }
    if (chunk) send({ type: 'text', text: chunk });
    if (latched.size) clearLatched?.();
    if (enter) keyTap('Enter');
  }
  function flushText() {
    const value = softKeyboard.value.replace(/^\u200b/, '');
    if (value) {
      if (latched.size && /^[a-z\d]$/i.test(value)) {
        const code = /[a-z]/i.test(value) ? 'Key' + value.toUpperCase() : 'Digit' + value;
        const mods = modifiers();
        if (onBeforePaste && code === 'KeyV' && (((mods & 8) && !(mods & 1)) || (mods & 2)) && !(mods & 4)) {
          const consumed = consumeLatched ? consumeLatched() : [];
          const emit = emitKey || ((action, kcode, flags) => transmit({ type: 'key', action, code: kcode, modifiers: flags, repeat: false }));
          paste(
            () => {
              emit('down', code, mods);
              emit('up', code, mods);
              if (consumed.length) releaseLatchedCodes?.(consumed, emit);
            },
            undefined,
            () => {
              if (consumed.length) releaseLatchedCodes?.(consumed, emit);
            },
          );
        } else {
          if (onRemoteClipboardAction && (code === 'KeyC' || code === 'KeyX') && (((mods & 8) && !(mods & 1)) || (mods & 2)) && !(mods & 4)) {
            enqueue(() => onRemoteClipboardAction());
          }
          keyTap(code);
        }
      } else {
        sendText(value);
      }
    }
    resetField();
  }
  softKeyboard.addEventListener('beforeinput', (event) => {
    if (event.isComposing) return;
    const special = {
      deleteContentBackward: 'Backspace',
      deleteContentForward: 'Delete',
      insertLineBreak: 'Enter',
      insertParagraph: 'Enter',
    }[event.inputType];
    if (special && event.cancelable) {
      event.preventDefault();
      keyTap(special);
    }
  });
  softKeyboard.addEventListener('focus', () => {
    compositionCancelled = false;
  });
  softKeyboard.addEventListener('compositionstart', () => {
    compositionCancelled = false;
  });
  softKeyboard.addEventListener('input', (event) => {
    if (event.isComposing) return;
    if (compositionCancelled) {
      if (event.inputType === 'insertFromComposition' || event.inputType === 'insertCompositionText') {
        resetField();
        return;
      }
      compositionCancelled = false;
    }
    flushText();
  });
  softKeyboard.addEventListener('compositionend', () => {
    if (compositionCancelled) {
      resetField();
      return;
    }
    if (compositionTimer) clearTimeout(compositionTimer);
    compositionTimer = setTimeout(() => {
      compositionTimer = 0;
      if (compositionCancelled) resetField();
      else flushText();
    }, 0);
  });
  softKeyboard.addEventListener('blur', cancelSoftKeyboard);

  return {
    renderCursor,
    updateHudAvoidance,
    clearHudAvoidance: () => statsHud?.classList.remove('cursor-near'),
    moveTrackpad,
    cancelGesture,
    sendText,
    cancelSoftKeyboard,
    isTouchGestureActive: () => Boolean(gesture),
    openSoftKeyboard() {
      compositionCancelled = false;
      resetField();
      softKeyboard.focus({ preventScroll: true });
    },
    closeSoftKeyboard() {
      if (document.activeElement === softKeyboard) stage.focus({ preventScroll: true });
    },
    isSoftKeyboardOpen: () => document.activeElement === softKeyboard,
  };
}
