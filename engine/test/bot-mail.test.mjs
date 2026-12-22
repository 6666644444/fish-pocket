import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import test from 'node:test';

// ds-bot loads mailparser on demand. Its HTML converter needs to load the
// ESM-only domutils override in both the bot and the CommonJS workbench.
test('Bot mail converts HTML to Unicode text with links in both module formats', async () => {
  const fromBot = createRequire(import.meta.resolve('ds-bot'));
  const body = Buffer.from([
    'Subject: Study notes',
    'MIME-Version: 1.0',
    'Content-Type: text/html; charset=utf-8',
    'Content-Transfer-Encoding: 8bit',
    '',
    '<p>学习 &amp; café <a href="https://example.org/notes">资料</a></p>',
  ].join('\r\n'));
  for (const { simpleParser } of [await import('mailparser'), fromBot('mailparser')]) {
    const message = await simpleParser(body);
    assert.ifError(message.textConversionError);
    assert.match(message.text, /学习 & café/);
    assert.match(message.text, /资料/);
    assert.ok(message.text.includes('https://example.org/notes'));
  }
});
