// Runs on a Shelly Gen2+ plug that powers a Raspberry Pi. Samples the plug once a second and records
// what happened to the Pi's supply in the plug's key-value store, where it outlives the Pi being
// off: the Pi's load crossing ON_WATTS, mains voltage sags, the relay switching and this script
// starting. Times are epoch milliseconds; events wait in memory until the plug's clock is set.
// pi-plug on the Pi reads them back.

let ON_WATTS = 2.5;
let SAG_RATIO = 0.9;
let CONFIRM_SAMPLES = 3;
let SLOTS = 32;
let PREFIX = "pi-power.";

let seq = -1;
let pending = [];
let writing = false;
let piOn = null;
let output = null;
let lastW = null;
let flip = null;
let vRef = null;
let sag = null;
let minute = null;
let lastMinute = null;

function newMinute() {
  return { n: 0, wsum: 0, vsum: 0, wmin: null, wmax: null, vmin: null, vmax: null };
}

function lower(a, b) {
  return a === null || b < a ? b : a;
}

function higher(a, b) {
  return a === null || b > a ? b : a;
}

function round1(x) {
  return Math.round(x * 10) / 10;
}

function clockSet() {
  return Date.now() > 1.6e12;
}

function wallTime(uptimeMs) {
  return Math.round(Date.now() - (Shelly.getUptimeMs() - uptimeMs));
}

function recentVmin() {
  if (lastMinute === null || lastMinute.vmin === null) return minute.vmin;
  return lower(minute.vmin, lastMinute.vmin);
}

function flush() {
  if (writing || seq < 0 || pending.length === 0 || !clockSet()) return;
  let ev = JSON.parse(JSON.stringify(pending[0]));
  ev.n = seq;
  ev.at = wallTime(ev.at);
  writing = true;
  Shelly.call("KVS.Set", { key: PREFIX + (seq % SLOTS), value: JSON.stringify(ev) }, function (result, code) {
    writing = false;
    if (code === 0) {
      pending.splice(0, 1);
      seq = seq + 1;
    }
    flush();
  });
}

function record(ev) {
  pending.push(ev);
  flush();
}

function loadSeq() {
  Shelly.call("KVS.GetMany", { match: PREFIX + "*" }, function (result, code) {
    if (code !== 0) {
      Timer.set(5000, false, loadSeq);
      return;
    }
    let next = 0;
    for (let i = 0; i < result.items.length; i++) {
      let n = JSON.parse(result.items[i].value).n;
      if (n + 1 > next) next = n + 1;
    }
    seq = next;
    flush();
  });
}

function watchLoad(w, v, now) {
  let on = w >= ON_WATTS;
  if (piOn === null) {
    piOn = on;
  } else if (on === piOn) {
    flip = null;
  } else if (flip === null) {
    flip = { at: now, before: lastW, sum: w, n: 1 };
  } else {
    flip.sum += w;
    flip.n += 1;
    if (flip.n >= CONFIRM_SAMPLES) {
      piOn = on;
      record({
        e: on ? "on" : "off",
        at: flip.at,
        w0: flip.before,
        w1: round1(flip.sum / flip.n),
        v: v,
        vmin: recentVmin(),
      });
      flip = null;
    }
  }
  if (flip === null) lastW = w;
}

function watchVoltage(v, now) {
  if (vRef === null) vRef = v;
  if (v < SAG_RATIO * vRef) {
    if (sag === null) sag = { at: now, vmin: v };
    sag.vmin = lower(sag.vmin, v);
    return;
  }
  if (sag !== null) {
    record({ e: "sag", at: sag.at, s: round1((now - sag.at) / 1000), vmin: sag.vmin, vref: round1(vRef) });
    sag = null;
  }
  vRef = vRef + (v - vRef) / 600;
}

function watchOutput(st, now) {
  if (output !== null && st.output !== output) {
    record({ e: st.output ? "relay-on" : "relay-off", at: now, src: st.source });
  }
  output = st.output;
}

function sample() {
  let now = Shelly.getUptimeMs();
  let st = Shelly.getComponentStatus("switch", 0);
  let w = st.apower;
  let v = st.voltage;
  minute.n += 1;
  minute.wsum += w;
  minute.vsum += v;
  minute.wmin = lower(minute.wmin, w);
  minute.wmax = higher(minute.wmax, w);
  minute.vmin = lower(minute.vmin, v);
  minute.vmax = higher(minute.vmax, v);
  if (minute.n >= 60) {
    lastMinute = minute;
    minute = newMinute();
  }
  watchOutput(st, now);
  watchVoltage(v, now);
  watchLoad(w, v, now);
  flush();
}

function serveStatus(request, response) {
  let m = lastMinute;
  response.code = 200;
  response.headers = [["Content-Type", "application/json"]];
  response.body = JSON.stringify({
    minute:
      m === null
        ? null
        : { w: round1(m.wsum / m.n), wmin: m.wmin, wmax: m.wmax, v: round1(m.vsum / m.n), vmin: m.vmin, vmax: m.vmax },
    pi_on: piOn,
    on_watts: ON_WATTS,
    vref: vRef === null ? null : round1(vRef),
    seq: seq,
    pending: pending.length,
  });
  response.send();
}

minute = newMinute();
record({ e: "start", at: Shelly.getUptimeMs(), up: Math.round(Shelly.getUptimeMs() / 1000) });
loadSeq();
HTTPServer.registerEndpoint("status", serveStatus);
Timer.set(1000, true, sample);
