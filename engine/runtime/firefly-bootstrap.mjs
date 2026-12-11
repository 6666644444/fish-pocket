// Firefly's startup seam is called after iOS module redirects and before DSH
// loads the profile. Everything that installs bundled Firefly plugins stays here.
import path from 'node:path';
import { parentPort } from 'node:worker_threads';
import { recoverFishBinding } from './fish-binding-store.mjs';
import { seedChatPlugins } from './chat-plugin-install.mjs';

export async function prepareFireflyPlugins({ engine, home }) {
  try {
    recoverFishBinding();
    delete process.env.FIREFLY_FISH_RECOVERY_FAILED;
  } catch {
    // Never mount an uncertain identity, or bring down unrelated DSH sessions.
    process.env.FIREFLY_FISH_RECOVERY_FAILED = '1';
    console.warn('[firefly-chat] Fish binding recovery failed. Journal retained.');
  }
  try {
    const defaults = await seedChatPlugins({
      home,
      source: path.join(engine, 'chat-plugins'),
      installAnchor: path.join(engine, 'node_modules/@deepseek-ai/dsh/package.json'),
    });
    if (['verified', 'installed', 'repaired'].includes(defaults.status['@ssamurias/dsh-fish'])) {
      parentPort?.postMessage({ type: 'dsh-ios/fish-starting' });
    }
    if (defaults.defaultTone) process.env.FIREFLY_DEFAULT_BOT_TONE = '1';
  } catch (error) {
    console.error('[firefly] chat plugins could not be prepared', error);
  }
}
