import { mkdtemp, open, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';

const MAX_VIDEO_BYTES = 128 * 1024 * 1024;

// The iOS FFmpeg build is file-only. Download with Node, then let FFmpeg seek locally.
export async function downloadFishVideo(url, { referer, userAgent, fetchImpl = fetch }) {
  const dir = await mkdtemp(path.join(tmpdir(), 'firefly-fish-'));
  const file = path.join(dir, 'input.mp4');
  const dispose = () => rm(dir, { recursive: true, force: true });
  let written = 0;
  let total;
  const deadline = AbortSignal.timeout(180_000);
  try {
    const output = await open(file, 'wx');
    try {
      for (let attempt = 0; attempt < 3; attempt++) {
        let response;
        try {
          response = await fetchImpl(url, {
            headers: {
              referer, 'user-agent': userAgent, 'accept-encoding': 'identity',
              ...(written ? { range: `bytes=${written}-` } : {}),
            },
            signal: AbortSignal.any([deadline, AbortSignal.timeout(90_000)]),
          });
          if (response.status !== (written ? 206 : 200) || !response.body) {
            throw new Error(`video download returned HTTP ${response.status}`);
          }
          if (written) {
            const range = /^bytes (\d+)-(\d+)\/(\d+)$/.exec(response.headers.get('content-range') ?? '');
            if (!range || Number(range[1]) !== written || Number(range[2]) + 1 !== Number(range[3])
                || (total !== undefined && Number(range[3]) !== total)) {
              throw new Error('video server returned an inconsistent range');
            }
            total = Number(range[3]);
          } else {
            const length = response.headers.get('content-length');
            if (length !== null) total = Number(length);
          }
          if (total > MAX_VIDEO_BYTES) throw new RangeError('video is larger than 128 MB');
          for await (const chunk of response.body) {
            if (written + chunk.length > MAX_VIDEO_BYTES) throw new RangeError('video is larger than 128 MB');
            let offset = 0;
            while (offset < chunk.length) {
              const { bytesWritten } = await output.write(chunk, offset, chunk.length - offset, written);
              if (!bytesWritten) throw new Error('could not write downloaded video');
              offset += bytesWritten;
              written += bytesWritten;
            }
          }
          if (!written || (total !== undefined && written !== total)) throw new Error('video download was incomplete');
          return { file, dir, dispose };
        } catch (error) {
          await response?.body?.cancel().catch(() => {});
          if (attempt === 2 || deadline.aborted || error instanceof RangeError) throw error;
        }
      }
    } finally {
      await output.close();
    }
  } catch (error) {
    await dispose().catch(() => {});
    throw error;
  }
}
