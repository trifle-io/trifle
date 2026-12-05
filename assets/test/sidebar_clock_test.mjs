import assert from 'node:assert/strict';
import test from 'node:test';
import { SidebarClock } from '../js/hooks/sidebar_clock.mjs';

test('the sidebar clock follows the selected zone and compares its date with the browser date', (t) => {
  const browserZone = process.env.TZ;
  process.env.TZ = 'Asia/Dubai';
  t.after(() => {
    if (browserZone === undefined) delete process.env.TZ;
    else process.env.TZ = browserZone;
  });
  t.mock.timers.enable({ apis: ['Date', 'setTimeout'], now: new Date('2026-12-31T19:59:59Z') });

  const elements = new Map();
  const clock = {
    ...SidebarClock,
    el: {
      dataset: { timeZone: 'Pacific/Kiritimati', timeZoneLabel: 'Kiritimati' },
      querySelector(selector) {
        const element = { setAttribute(name, value) { this[name] = value; } };
        elements.set(selector, element);
        return element;
      }
    }
  };
  const part = (name) => elements.get(`[data-clock-${name}]`);

  clock.mounted();
  assert.equal(part('time').textContent, '09:59');
  assert.equal(part('date').textContent, '2027-01-01');
  assert.equal(part('zone').textContent, 'Kiritimati');
  assert.equal(part('day-offset').textContent, '+1d');

  t.mock.timers.tick(1_000);
  assert.equal(part('time').textContent, '10:00');
  assert.equal(part('day-offset').textContent, '');
  assert.equal(part('hour-hand').transform, 'rotate(300 16 16)');
  assert.equal(part('minute-hand').transform, 'rotate(0 16 16)');

  clock.el.dataset.timeZone = 'Africa/Abidjan';
  clock.el.dataset.timeZoneLabel = 'Abidjan';
  clock.updated();
  assert.equal(part('time').textContent, '20:00');
  assert.equal(part('date').textContent, '2026-12-31');
  assert.equal(part('zone').textContent, 'Abidjan');
  assert.equal(part('zone-name').textContent, 'Africa/Abidjan');
  assert.match(clock.el.title, /Africa\/Abidjan$/);
  assert.equal(part('day-offset').textContent, '-1d');

  t.mock.timers.tick(15_000);
  assert.equal(part('second-hand').transform, 'rotate(90 16 16)');
  assert.equal(part('timestamp').dateTime, '2026-12-31T20:00:15.000Z');
  assert.equal(part('zone').textContent, 'Abidjan');

  clock.destroyed();
  t.mock.timers.tick(1_000);
  assert.equal(part('second-hand').transform, 'rotate(90 16 16)');
});
