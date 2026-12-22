import { t } from './i18n.js';

const $ = (id) => document.getElementById(id);

function el(tag, text, css) {
  const n = document.createElement(tag);
  if (text) n.textContent = text;
  if (css) n.className = css;
  return n;
}

export function installMobileUI({
  touchViewer,
  zoom,
  input,
  getHost,
  getPrefs,
  save,
  closePanel,
  restoreStageFocus,
}) {
  const dockActions = $('dockActions');
  const dockKeyboard = $('dockKeyboard');
  const dockVoice = $('dockVoice');
  const dockBackspace = $('dockBackspace');
  const mouseButton = $('mouseButton');
  const keyBar = $('keyBar');
  const softKeyboard = $('softKeyboard');
  const voiceDraftBar = $('voiceDraftBar');
  const voiceDraftInput = $('voiceDraftInput');
  let focusTransferUntil = 0;
  let draftTogglePointer = null;

  function refreshTouchMode() {
    dockActions.hidden = !touchViewer || !keyBar.hidden || !voiceDraftBar.hidden;
    if (!touchViewer) return;
    const prefs = getPrefs();
    if (!prefs) return;
    const trackpad = prefs.touch !== 'direct';
    mouseButton.setAttribute('aria-pressed', String(trackpad));
    if (trackpad) input.showCursor();
    else input.syncCursor();
  }

  mouseButton.onclick = () => {
    const prefs = getPrefs();
    if (!prefs) return;
    prefs.touch = prefs.touch === 'direct' ? 'trackpad' : 'direct';
    save();
    refreshTouchMode();
    restoreStageFocus?.(mouseButton);
  };

  const unobstructedHeightByWidth = new Map();
  let hadVisibleKeyboard = false;
  let fullViewportHeight = window.visualViewport?.height || window.innerHeight || 0;
  if (window.innerWidth > 0 && fullViewportHeight > 0) {
    unobstructedHeightByWidth.set(window.innerWidth, fullViewportHeight);
  }
  let kbOpenWidth = 0;
  let kbBaselineHeight = 0;

  function hideKeyBar() {
    hadVisibleKeyboard = false;
    keyBar.hidden = true;
    zoom?.setKeyboardInset?.(0);
    refreshTouchMode();
  }

  function dismissSoftKeyboard() {
    hideKeyBar();
    input.closeSoftKeyboard();
  }

  function syncKeyBarPosition() {
    if (!voiceDraftBar.hidden || draftTogglePointer !== null) return;
    if (window.scrollY !== 0 || window.scrollX !== 0) window.scrollTo(0, 0);
    const vv = window.visualViewport;
    const currentWidth = window.innerWidth || 0;
    const currentHeight = vv ? vv.height : (window.innerHeight || 0);
    const kbOffset = vv ? Math.max(0, window.innerHeight - vv.height - vv.offsetTop) : 0;
    keyBar.style.setProperty('--kb-offset', kbOffset + 'px');
    if (keyBar.hidden) {
      fullViewportHeight = currentHeight;
      if (currentWidth > 0 && currentHeight > 0) {
        unobstructedHeightByWidth.set(currentWidth, currentHeight);
      }
    } else {
      if (currentWidth !== kbOpenWidth) {
        const prevWidth = kbOpenWidth;
        const prevBaseline = kbBaselineHeight;
        kbOpenWidth = currentWidth;
        const known = unobstructedHeightByWidth.get(currentWidth);
        if (known != null) {
          kbBaselineHeight = known;
        } else {
          const sw = window.screen?.width || 0;
          const sh = window.screen?.height || 0;
          const prevScreenH = prevWidth > 0 && sw > 0 && sh > 0
            ? (Math.abs(prevWidth - sw) <= Math.abs(prevWidth - sh) ? sh : sw)
            : 0;
          const chromeInset = prevScreenH > prevBaseline && prevBaseline > 0
            ? Math.min(120, prevScreenH - prevBaseline)
            : 0;
          kbBaselineHeight = Math.max(currentHeight, prevWidth - chromeInset);
        }
      }
      const layoutShrink = Math.max(0, kbBaselineHeight - currentHeight);
      const effectiveKbHeight = Math.max(kbOffset, layoutShrink);
      if (effectiveKbHeight >= 80) {
        hadVisibleKeyboard = true;
      } else if (hadVisibleKeyboard && effectiveKbHeight < 75 && performance.now() >= focusTransferUntil) {
        dismissSoftKeyboard();
        return;
      }
    }
    const barHeight = keyBar.offsetHeight || 82;
    const rowHeight = keyBar.querySelector('.keyBarRow')?.offsetHeight || 32;
    const rowMargin = rowHeight + 4;
    const inset = keyBar.hidden ? 0 : kbOffset + barHeight;
    zoom?.setKeyboardInset?.(inset, input.getAnchorClientY?.(), rowMargin);
  }
  if (touchViewer) {
    window.addEventListener('resize', syncKeyBarPosition);
    window.visualViewport?.addEventListener('resize', syncKeyBarPosition);
    window.visualViewport?.addEventListener('scroll', syncKeyBarPosition);
  }

  const modButtons = new Map();
  input.onModifiersChange = () => {
    for (const [code, b] of modButtons) {
      b.setAttribute('aria-pressed', String(input.hasModifier(code)));
    }
  };

  const preventBlur = (btn) => {
    btn.addEventListener('pointerdown', (event) => event.preventDefault());
    btn.addEventListener('mousedown', (event) => event.preventDefault());
  };

  function syncVoiceDraftPosition() {
    if (voiceDraftBar.hidden) return;
    const vv = window.visualViewport;
    const offset = vv ? Math.max(0, window.innerHeight - vv.height - vv.offsetTop) : 0;
    voiceDraftBar.style.setProperty('--voice-kb-offset', offset > 0 ? offset + 'px' : 'env(safe-area-inset-bottom, 0px)');
  }

  function openVoiceDraft() {
    draftTogglePointer = null;
    closePanel();
    if (!keyBar.hidden || input.isSoftKeyboardOpen()) dismissSoftKeyboard();
    voiceDraftBar.hidden = false;
    refreshTouchMode();
    syncVoiceDraftPosition();
    voiceDraftInput.focus();
  }

  function closeVoiceDraft(trigger) {
    voiceDraftBar.hidden = true;
    voiceDraftInput.blur();
    zoom?.setKeyboardInset?.(0);
    refreshTouchMode();
    restoreStageFocus?.(trigger);
  }

  function buildKeyBar() {
    for (const row of keyBar.querySelectorAll('.keyBarRow')) row.remove();
    modButtons.clear();
    const platform = getHost()?.platform;
    const isWin = platform === 'windows';
    const isLinux = platform === 'linux';
    const mods = isWin
      ? [
          ['ControlLeft', 'Ctrl'],
          ['MetaLeft', 'Win'],
          ['AltLeft', 'Alt'],
          ['ShiftLeft', 'Shift'],
        ]
      : isLinux
        ? [
            ['ControlLeft', 'Ctrl'],
            ['MetaLeft', 'Super'],
            ['AltLeft', 'Alt'],
            ['ShiftLeft', 'Shift'],
          ]
        : [
            ['ControlLeft', '⌃'],
            ['AltLeft', '⌥'],
            ['MetaLeft', '⌘'],
            ['ShiftLeft', '⇧'],
          ];
    const quickCombos =
      isWin || isLinux
        ? [
            ['ControlLeft', 'KeyC', '^C'],
            ['ControlLeft', 'KeyV', '^V'],
          ]
        : [
            ['MetaLeft', 'KeyC', '⌘C'],
            ['MetaLeft', 'KeyV', '⌘V'],
          ];

    const addTap = (row, code, label) => {
      const b = el('button', label);
      b.type = 'button';
      preventBlur(b);
      b.onclick = () => input.keyTap(code);
      row.append(b);
    };

    const addMod = (row, code, label) => {
      const b = el('button', label);
      b.type = 'button';
      b.setAttribute('aria-pressed', String(input.hasModifier(code)));
      preventBlur(b);
      b.onclick = () => input.toggleModifier(code);
      modButtons.set(code, b);
      row.append(b);
    };

    /* Row 1: Single-tap controls & grouped solid-triangle arrow cluster (zero horizontal scrolling) */
    const topRow = el('div', null, 'keyBarRow');
    addTap(topRow, 'Escape', 'Esc');
    addTap(topRow, 'Tab', 'Tab');
    const arrowGroup = el('div', null, 'keyBarArrows');
    for (const [code, label] of [
      ['ArrowUp', '▲'],
      ['ArrowDown', '▼'],
      ['ArrowLeft', '◀'],
      ['ArrowRight', '▶'],
    ]) {
      addTap(arrowGroup, code, label);
    }
    topRow.append(arrowGroup);
    addTap(topRow, 'Delete', 'Del');
    const draftToggle = el('button', null, 'draftToggle');
    draftToggle.type = 'button';
    draftToggle.dataset.i18nAria = 'voice.open';
    draftToggle.setAttribute('aria-label', t('voice.open'));
    draftToggle.setAttribute('aria-controls', 'voiceDraftBar');
    draftToggle.append(dockVoice.firstElementChild.cloneNode(true));
    // Safari can blur the soft keyboard before dispatching the mic click.
    draftToggle.addEventListener('pointerdown', (event) => {
      if (event.isPrimary && event.button === 0) draftTogglePointer = event.pointerId;
    });
    draftToggle.onclick = openVoiceDraft;
    topRow.append(draftToggle);

    /* Row 2: One-shot sticky modifiers (physical keyboard order) + Copy/Paste + pinned Dismiss */
    const botRow = el('div', null, 'keyBarRow');
    for (const [code, label] of mods) addMod(botRow, code, label);
    for (const [modCode, keyCode, label] of quickCombos) {
      const b = el('button', label);
      b.type = 'button';
      preventBlur(b);
      b.onclick = () => input.keyCombo(modCode, keyCode);
      botRow.append(b);
    }

    const hideBtn = el('button', '⌄', 'keyBarHide');
    hideBtn.type = 'button';
    hideBtn.setAttribute('aria-label', t('keys.hide'));
    preventBlur(hideBtn);
    hideBtn.onclick = () => {
      dismissSoftKeyboard();
      restoreStageFocus?.(hideBtn);
    };
    botRow.append(hideBtn);
    keyBar.append(topRow, botRow);
  }

  function showKeyBar() {
    if (!touchViewer || !keyBar.hidden || !voiceDraftBar.hidden) return;
    hadVisibleKeyboard = false;
    const currentWidth = window.innerWidth || 0;
    const currentHeight = window.visualViewport?.height || window.innerHeight || 0;
    kbOpenWidth = currentWidth;
    kbBaselineHeight = unobstructedHeightByWidth.get(currentWidth) ?? (fullViewportHeight || currentHeight);
    buildKeyBar();
    keyBar.hidden = false;
    refreshTouchMode();
    syncKeyBarPosition();
    setTimeout(syncKeyBarPosition, 120);
  }

  function hideUnfocusedKeyBar() {
    if (keyBar.hidden || draftTogglePointer !== null) return;
    const active = document.activeElement;
    if (active !== softKeyboard && !keyBar.contains(active)) hideKeyBar();
  }

  function onInputBlur(event) {
    if (event.relatedTarget === softKeyboard || keyBar.contains(event.relatedTarget)) return;
    setTimeout(hideUnfocusedKeyBar, 0);
  }

  function finishDraftTogglePress(event) {
    if (draftTogglePointer !== event.pointerId) return;
    setTimeout(() => {
      if (draftTogglePointer !== event.pointerId) return;
      draftTogglePointer = null;
      hideUnfocusedKeyBar();
      if (!keyBar.hidden) syncKeyBarPosition();
    }, 0);
  }

  function onInputFocus() {
    if (!keyBar.hidden) {
      focusTransferUntil = performance.now() + 250;
      setTimeout(syncKeyBarPosition, 260);
    }
    showKeyBar();
  }
  softKeyboard.addEventListener('focus', onInputFocus);
  softKeyboard.addEventListener('blur', onInputBlur);
  keyBar.addEventListener('focusout', onInputBlur);

  dockKeyboard.onclick = () => {
    closePanel();
    input.openSoftKeyboard();
  };

  if (touchViewer) {
    dockVoice.addEventListener('click', openVoiceDraft);
    if (dockBackspace) {
      let repeatTimer = null;
      let handledByPointer = false;
      const stopBackspaceRepeat = () => {
        if (repeatTimer) {
          clearTimeout(repeatTimer);
          repeatTimer = null;
        }
      };
      const scheduleBackspaceRepeat = (delay) => {
        repeatTimer = setTimeout(() => {
          repeatTimer = null;
          input.keyTap('Backspace');
          scheduleBackspaceRepeat(65);
        }, delay);
        repeatTimer?.unref?.();
      };
      dockBackspace.addEventListener('pointerdown', (event) => {
        if (event.button && event.button !== 0) return;
        event.preventDefault();
        handledByPointer = true;
        stopBackspaceRepeat();
        input.keyTap('Backspace');
        scheduleBackspaceRepeat(380);
      });
      dockBackspace.addEventListener('pointerup', stopBackspaceRepeat);
      dockBackspace.addEventListener('pointercancel', stopBackspaceRepeat);
      dockBackspace.addEventListener('pointerleave', stopBackspaceRepeat);
      dockBackspace.addEventListener('mousedown', (event) => event.preventDefault());
      dockBackspace.addEventListener('click', () => {
        if (handledByPointer) {
          handledByPointer = false;
          return;
        }
        input.keyTap('Backspace');
      });
      window.addEventListener('blur', stopBackspaceRepeat);
    }
    window.addEventListener('pointerup', finishDraftTogglePress);
    window.addEventListener('pointercancel', finishDraftTogglePress);
    window.visualViewport?.addEventListener('resize', syncVoiceDraftPosition);
    window.visualViewport?.addEventListener('scroll', syncVoiceDraftPosition);

    const clearButton = $('voiceDraftClear');
    preventBlur(clearButton);
    clearButton.onclick = () => {
      voiceDraftInput.value = '';
      voiceDraftInput.focus();
    };

    for (const [id, enter] of [['voiceDraftSend', false], ['voiceDraftSendEnter', true]]) {
      const button = $(id);
      preventBlur(button);
      button.onclick = () => {
        if (voiceDraftInput.value || enter) input.sendText(voiceDraftInput.value, { enter });
        voiceDraftInput.value = '';
        closeVoiceDraft(button);
      };
    }

    const closeButton = $('voiceDraftClose');
    closeButton.onclick = () => closeVoiceDraft(closeButton);
  }

  return { refreshTouchMode };
}
