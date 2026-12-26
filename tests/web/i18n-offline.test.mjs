import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const webDir = path.resolve(__dirname, '../../web');

test('i18n loads locale packs locally from /i18n without external CDN', async () => {
  const source = fs.readFileSync(path.join(webDir, 'i18n.js'), 'utf8');
  assert.doesNotMatch(source, /dl\.tailremote\.com/);

  const zhPath = path.join(webDir, 'i18n', 'zh-Hans.json');
  const zhPack = JSON.parse(fs.readFileSync(zhPath, 'utf8'));
  assert.equal(typeof zhPack['toolbar.display'], 'string');

  const requestedUrls = [];
  const origFetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    requestedUrls.push(String(url));
    return {
      ok: true,
      json: async () => zhPack,
    };
  };

  try {
    const i18n = await import('../../web/i18n.js');
    const loaded = await i18n.setLocale('zh-Hans');
    assert.equal(loaded, true);
    assert.equal(requestedUrls.length, 1);
    assert.match(requestedUrls[0], new RegExp(`^/i18n/zh-Hans\\.json\\?v=${i18n.I18N_VERSION}$`));
    assert.equal(i18n.t('toolbar.display'), zhPack['toolbar.display']);
  } finally {
    globalThis.fetch = origFetch;
  }
});
