// Firefly's startup seam is called after iOS module redirects and before DSH
// loads the profile. Everything that installs bundled Firefly plugins stays here.
import path from 'node:path';
import { seedChatPlugins } from './chat-plugin-install.mjs';

export async function prepareFireflyPlugins({ engine, home }) {
  try {
    const defaults = await seedChatPlugins({
      home,
      source: path.join(engine, 'chat-plugins'),
      installAnchor: path.join(engine, 'node_modules/@deepseek-ai/dsh/package.json'),
    });
    if (defaults.defaultTone) process.env.FIREFLY_DEFAULT_BOT_TONE = '1';
  } catch (error) {
    console.error('[firefly] chat plugins could not be prepared', error);
  }
}
