import assert from 'node:assert/strict';
import { registerHooks } from 'node:module';
import { test } from 'node:test';
import { patchInstalledModule } from '../runtime/package-compatibility.mjs';

const pkg = '@deepseek-ai/dsh-api-session-controller';
const controllerUrl = import.meta.resolve(pkg);
const hostUrl = import.meta.resolve(`${pkg}/typert`);
// Exercise the patched controller and both request codecs from the pinned
// package, with a synthetic live inbox and no model calls or files.
const hook = registerHooks({
  load(url, context, nextLoad) {
    const result = nextLoad(url, context);
    if (url !== controllerUrl && url !== hostUrl) return result;
    const patched = patchInstalledModule(url, result);
    assert.notEqual(patched, result, `required compatibility patch did not load: ${url}`);
    if (url === controllerUrl) return { ...patched, source: patched.source + '\nexport { SessionCommandController };' };
    return patched;
  },
});
const [{ SessionCommandController }, { TYPERT }] = await Promise.all([import(controllerUrl), import(hostUrl)])
  .finally(() => hook.deregister());
const { TYPERT: originalHost } = await import(`${hostUrl}?original`);

const block = (text) => ({ type: 'text', text });
const user = { kind: 'user', rpcId: 'fixture' };
const message = { role: 'user', id: 'item', source: user, content: [block('before')] };
const request = (expectedText = ['before'], expectedLane = 'next-turn', after = 'after') => ({
  sessionId: 'session', itemId: 'item',
  action: { kind: 'edit-if-current', expectedLane, expectedText, content: [block(after)] },
});

function fixture(nextTurn = [message], nextStep = []) {
  let replaced = 0;
  const inbox = {
    nextTurn, nextStep,
    replace(id, updated) {
      const lane = [this.nextTurn, this.nextStep].find((items) => items.some((item) => item.id === id));
      lane[lane.findIndex((item) => item.id === id)] = updated;
      replaced++;
    },
  };
  const agent = { inbox, session: { header: {} } };
  const commands = new SessionCommandController({ agents: new Map([['session', agent]]) }, {}, '.');
  return { commands, inbox, replaced: () => replaced };
}

test('both gateway codecs require the distinct guarded edit and retain the displayed value', () => {
  const queueParameter = (host) => host.invocations.find(({ namespace, method }) =>
    namespace === 'session' && method === 'updateQueue').parameters[0];
  const parameter = queueParameter(TYPERT);
  for (const codec of [parameter.codec, parameter.strictCodec]) {
    const schema = codec.create();
    assert.deepEqual(schema.parse(request()), request());
    assert.equal(schema.safeParse({ ...request(), action: { kind: 'edit-if-current', content: [block('new')] } }).success, false);
    assert.equal(schema.safeParse({ ...request(), action: { kind: 'edit', content: [block('legacy')] } }).success, true);
  }
  const original = queueParameter(originalHost);
  assert.equal(original.codec.create().safeParse(request()).success, false);
  assert.equal(original.strictCodec.create().safeParse(request()).success, false);
});

test('pending text can be edited once without replacing a newer value or moving the item', async () => {
  const { commands, inbox, replaced } = fixture();
  assert.deepEqual(await commands.updateQueue(request()), { accepted: true });
  await assert.rejects(commands.updateQueue(request(['before'], 'next-turn', 'other draft')), { code: 'session/queue-item-changed' });
  assert.equal(replaced(), 1);
  assert.equal(inbox.nextTurn[0].id, message.id);
  assert.deepEqual(inbox.nextTurn[0].source, user);
  assert.deepEqual(inbox.nextTurn[0].content, [block('after')]);
});

test('an edit racing a steer, attachment, or claim does not mutate the inbox', async () => {
  const cases = [
    [fixture([], [message]), 'session/queue-item-changed'],
    [fixture([{ ...message, content: [...message.content, { type: 'image' }] }]), 'session/queue-item-changed'],
    [fixture([{ ...message, content: [block('be'), block('fore')] }]), 'session/queue-item-changed'],
    [fixture([], []), 'session/queue-item-not-found'],
  ];
  for (const [{ commands, replaced }, code] of cases) {
    await assert.rejects(commands.updateQueue(request()), { code });
    assert.equal(replaced(), 0);
  }
});

test('the guarded next-step action still uses the normal edit validation', async () => {
  const { commands, inbox, replaced } = fixture([], [message]);
  await assert.rejects(commands.updateQueue(request(['before'], 'next-step', '   ')), { code: 'gateway/bad-request' });
  assert.equal(replaced(), 0);
  assert.deepEqual(await commands.updateQueue(request(['before'], 'next-step')), { accepted: true });
  assert.deepEqual(inbox.nextStep[0].content, [block('after')]);
});
