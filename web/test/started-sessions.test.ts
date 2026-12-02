import { test } from 'node:test';
import assert from 'node:assert/strict';
import { STARTED_TTL_MS, startedSummary, type StartedSession } from '../src/startedSessions.js';

/** A session started here keeps a summary until its machine lists it — the
 *  second chat started in another column no longer takes it away (02.12.2026). */
const list: StartedSession[] = [
  { machineId: 'm', sessionId: 'one', cwd: '/srv/a', project: 'a', at: 1 },
  { machineId: 'm', sessionId: 'two', cwd: '/srv/b', source: 'codex', provider: 'opencode', at: 2 },
];

test('each started session resolves to its own summary', () => {
  assert.equal(startedSummary(list, 'm', 'one', 5)?.cwd, '/srv/a');
  const two = startedSummary(list, 'm', 'two', 5)!;
  assert.equal(two.source, 'codex');
  assert.equal(two.provider, 'opencode');
  assert.equal('project' in two, false);
});

test('nothing else resolves through it', () => {
  assert.equal(startedSummary(list, 'other', 'one', 5), undefined);
  assert.equal(startedSummary(list, 'm', 'three', 5), undefined);
  assert.equal(startedSummary(list, 'm', '', 5), undefined);
});

test('one the machine never listed expires', () => {
  assert.ok(startedSummary(list, 'm', 'one', 1 + STARTED_TTL_MS - 1));
  assert.equal(startedSummary(list, 'm', 'one', 1 + STARTED_TTL_MS), undefined);
});
