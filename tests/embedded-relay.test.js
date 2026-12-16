import assert from 'node:assert/strict';
import test from 'node:test';
import { openEmbeddedRelay } from '../src/embedded-relay.js';

test('Sniper Duels keeps relaying when one guest lane is unavailable', () => {
  const subscriptions = new Map();
  const messages = [];
  const relay = openEmbeddedRelay({
    client: {
      channel: topic => ({
        on() {},
        subscribe: callback => subscriptions.set(topic.split(':').slice(3).join(':'), callback),
      }),
    },
    game: { slug: 'sniper-duels' },
    room: { id: 'room', round: 1, host_id: 'host' },
    actor: 'host',
    keys: new Map([['first', 'first-key'], ['second', 'second-key']]),
    port: { postMessage: message => messages.push(message) },
  });

  relay.update(new Set(['host', 'first', 'second']));
  subscriptions.get('host')('SUBSCRIBED');
  subscriptions.get('peer:second')('CHANNEL_ERROR');
  subscriptions.get('peer:first')('SUBSCRIBED');
  assert.deepEqual(messages, [{ type: 'relay-wait' }, { type: 'relay-open' }]);

  subscriptions.get('peer:second')('SUBSCRIBED');
  subscriptions.get('peer:second')('CLOSED');
  assert.equal(messages.length, 2);

  subscriptions.get('peer:first')('CLOSED');
  assert.deepEqual(messages.at(-1), { type: 'relay-wait' });
});
