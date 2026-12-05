const secondMs = 1_000;
const dayMs = 86_400_000;

const clockFormatter = (timeZone) => new Intl.DateTimeFormat('en-US', {
  timeZone,
  year: 'numeric',
  month: '2-digit',
  day: '2-digit',
  hour: '2-digit',
  minute: '2-digit',
  second: '2-digit',
  hourCycle: 'h23'
});

const rotate = (hand, degrees) => hand.setAttribute('transform', `rotate(${degrees} 16 16)`);

const setText = (element, value) => {
  if (element.textContent !== value) element.textContent = value;
};

export const SidebarClock = {
  mounted() {
    this.startClock();
  },

  updated() {
    this.startClock();
  },

  destroyed() {
    clearTimeout(this.clockTimer);
  },

  startClock() {
    clearTimeout(this.clockTimer);

    const timestamp = this.el.querySelector('[data-clock-timestamp]');
    const timeText = this.el.querySelector('[data-clock-time]');
    const dateText = this.el.querySelector('[data-clock-date]');
    const zoneText = this.el.querySelector('[data-clock-zone]');
    const zoneName = this.el.querySelector('[data-clock-zone-name]');
    const offsetBadge = this.el.querySelector('[data-clock-day-offset]');
    const hourHand = this.el.querySelector('[data-clock-hour-hand]');
    const minuteHand = this.el.querySelector('[data-clock-minute-hand]');
    const secondHand = this.el.querySelector('[data-clock-second-hand]');

    let timeZone = this.el.dataset.timeZone || 'UTC';
    let timeZoneLabel = this.el.dataset.timeZoneLabel || timeZone;
    let formatter;
    try {
      formatter = clockFormatter(timeZone);
    } catch (error) {
      if (!(error instanceof RangeError)) throw error;
      timeZone = 'UTC';
      timeZoneLabel = timeZone;
      formatter = clockFormatter(timeZone);
    }

    setText(zoneText, timeZoneLabel);
    setText(zoneName, timeZone);

    const tick = () => {
      const now = new Date();
      const { year, month, day, hour, minute, second } = Object.fromEntries(
        formatter.formatToParts(now).map(({ type, value }) => [type, value])
      );

      const time = `${hour}:${minute}`;
      const date = `${year}-${month}-${day}`;
      setText(timeText, time);
      setText(dateText, date);
      timestamp.dateTime = now.toISOString();
      this.el.title = `${time} · ${date} · ${timeZone}`;

      rotate(hourHand, (Number(hour) % 12 + Number(minute) / 60) * 30);
      rotate(minuteHand, (Number(minute) + Number(second) / 60) * 6);
      rotate(secondHand, Number(second) * 6);

      const sourceDay = Date.UTC(Number(year), Number(month) - 1, Number(day));
      const localDay = Date.UTC(now.getFullYear(), now.getMonth(), now.getDate());
      const offset = (sourceDay - localDay) / dayMs;
      const badge = offset === 0 ? '' : `${offset > 0 ? '+' : ''}${offset}d`;
      setText(offsetBadge, badge);

      this.clockTimer = setTimeout(tick, secondMs - now.getTime() % secondMs);
    };

    tick();
  }
};
