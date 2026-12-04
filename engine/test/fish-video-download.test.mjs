import assert from 'node:assert/strict';
import { readFile, stat } from 'node:fs/promises';
import { test } from 'node:test';
import { downloadFishVideo } from '../runtime/fish-video-download.mjs';

test('Fish resumes a partial video to one seekable temporary file without forwarding credentials', async (t) => {
  const requests = [];
  const result = await downloadFishVideo('https://cdn.example.test/video', {
    referer: 'https://www.bilibili.com/', userAgent: 'Fish test',
    fetchImpl: async (_url, { headers }) => {
      requests.push(headers);
      if (!headers.range) return new Response('head', { headers: { 'content-length': '8' } });
      return new Response('tail', { status: 206, headers: { 'content-range': 'bytes 4-7/8' } });
    },
  });
  t.after(result.dispose);
  assert.equal(requests[1].range, 'bytes=4-');
  assert.ok(requests.every((headers) => !headers.cookie && !headers.authorization));
  assert.equal(await readFile(result.file, 'utf8'), 'headtail');
  await result.dispose();
  await assert.rejects(stat(result.dir), { code: 'ENOENT' });
});
