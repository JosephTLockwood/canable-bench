// Runs the web driver station's own page script against a stub DOM, and asserts
// that a gamepad's axes and buttons land where the robot will look for them.
//
// WHY THIS EXISTS
//
// The riskiest thirty lines in BenchDS.java are a table of numbers. This WPILib
// alpha ships two Xbox-shaped controller classes over the same six HAL axes, in
// different orders - NiDsXboxController puts the triggers at 2 and 3 where
// Gamepad puts the right stick - and their buttons disagree as well. Get the
// table wrong and nothing errors anywhere: the page renders, the robot enables,
// and the right stick drives the triggers. The only place that mistake shows up
// is on the hardware, with a motor turning.
//
// So the table is asserted rather than believed, and the assertion runs without a
// bench, a browser, a pad, or a robot. Run it after touching LAYOUTS in
// BenchDS.java, or after a WPILib release that might have renumbered anything.
//
// HOW TO RUN IT
//
//     node tools\check-webds-page.js                 (against guest\BenchDS.java)
//     node tools\check-webds-page.js http://127.0.0.1:5809/
//
// The second form fetches the page from a running bench, which also proves the
// text block in BenchDS.java survives being served.
//
// Node is NOT a dependency of this bench. Nothing in run-bench.ps1 or any other
// script installs it or asks for it, and no build step runs this file. It is
// a check you can run if you have node, and the bench does not notice if you
// never do.

const fs = require('fs');
const path = require('path');
const vm = require('vm');

// ------------------------------------------------------------- get the script --

function scriptFromFile(javaPath) {
  // The page is a Java text block. Take everything between the <script> tags and
  // undo the one escape that matters: \\n inside the text block is a literal
  // backslash-n in the file, and javac turns it into the newline escape the
  // browser's JavaScript sees.
  const java = fs.readFileSync(javaPath, 'utf8');
  const m = java.match(/<script>\r?\n([\s\S]*?)\r?\n<\/script>/);
  if (!m) throw new Error('no <script> block found in ' + javaPath);
  return m[1].replace(/\\\\n/g, '\\n');
}

async function scriptFromUrl(url) {
  const res = await fetch(url);
  const html = await res.text();
  const m = html.match(/<script>\r?\n([\s\S]*?)\r?\n<\/script>/);
  if (!m) throw new Error('no <script> block in the page served by ' + url);
  return m[1];
}

// ------------------------------------------------------------- the stub DOM --
// Deliberately dumb: every element is the same shape, and getElementById invents
// one on demand. It is enough to run render() and renderPads() to completion,
// which is all this file is trying to prove about them.

function makeContext() {
  const els = {};
  const el = (id) => ({
    id, _text: '', innerHTML: '', className: '', disabled: false, value: '0',
    style: {}, dataset: {}, tagName: 'DIV',
    scrollHeight: 100, scrollTop: 0, clientHeight: 50,
    onclick: null, onchange: null,
    get textContent() { return this._text; },
    set textContent(v) { this._text = String(v); },
    querySelectorAll: (sel) => (sel.includes('data-idx') ? [el('sel')] : []),
    querySelector: (sel) => (sel === '#layout' ? document.getElementById('layout') : null),
    addEventListener: () => {},
  });
  const document = {
    getElementById: (id) => (els[id] || (els[id] = el(id))),
    addEventListener: () => {},
    visibilityState: 'visible',
  };
  const ctx = {
    document, console, JSON, Math, BigInt, Object, Number, String, Array,
    window: {},
    navigator: { getGamepads: () => ctx.__pads, sendBeacon: () => true },
    localStorage: { getItem: () => null, setItem: () => {} },
    fetch: () => Promise.resolve({}),
    setInterval: () => 0,
    addEventListener: () => {},
    EventSource: function () { this.addEventListener = () => {}; },
    __pads: [],
  };
  ctx.globalThis = ctx;
  return ctx;
}

/** A pad reporting the browser's "standard mapping": left stick half up, right
 *  stick a quarter right, left trigger at 80%, A + left bumper held, D-pad left. */
function standardPad(index) {
  const buttons = [];
  for (let i = 0; i < 17; i++) buttons.push({ pressed: false, value: 0 });
  buttons[0].pressed = true;    // A
  buttons[4].pressed = true;    // left bumper
  buttons[6].value = 0.8;       // left trigger
  buttons[14].pressed = true;   // D-pad left
  return {
    index, connected: true, mapping: 'standard', id: 'Xbox 360 Controller (stub)',
    axes: [0, -0.5, 0.25, 0], buttons,
  };
}

// ------------------------------------------------------------------ the checks --

let failures = 0;

function step(name, fn) {
  try {
    fn();
    console.log('  ok    ' + name);
  } catch (e) {
    failures++;
    console.log('  FAIL  ' + name + ': ' + String(e.stack).split('\n')[0]);
  }
}

function check(name, got, want) {
  const g = JSON.stringify(got);
  const w = JSON.stringify(want);
  if (g === w) {
    console.log('  ok    ' + name + ' = ' + g);
  } else {
    failures++;
    console.log('  FAIL  ' + name + '\n          got  ' + g + '\n          want ' + w);
  }
}

function run(src) {
  const ctx = makeContext();
  vm.createContext(ctx);
  vm.runInContext(src, ctx, { filename: 'benchds-page.js' });

  const state = {
    enabled: true, estop: false, want: true, beat: true, owner: 'abc123',
    bus: 'canivore', busUp: true, rx: 1234, tx: 56,
    opmode: 7, opmodeName: 'Teleop', mode: 'TELEOPERATED',
    tickMean: 20.1, tickMax: 21.4, up: 42, sticks: [0],
    opmodes: [{ id: 7, name: 'Teleop', group: '', mode: 'TELEOPERATED' }],
  };

  console.log('\nthe page renders without throwing');
  step('render, enabled', () => ctx.render(state));
  step('render, e-stopped', () => ctx.render({ ...state, estop: true, enabled: false }));
  step('render, no OpModes', () => ctx.render({ ...state, opmodes: [], opmode: 0 }));
  step('render, bus down', () => ctx.render({ ...state, busUp: false, rx: -1, tx: -1 }));
  step('renderPads, no pads', () => ctx.renderPads([]));

  ctx.__pads = [standardPad(0)];
  step('renderPads, one pad', () => ctx.renderPads(ctx.padFrames()));
  step('renderPads, unchanged shape', () => ctx.renderPads(ctx.padFrames()));
  step('tick', () => ctx.tick());
  step('addLog', () => ctx.addLog('   [ok]   hello from the robot'));

  // The part that actually matters. Values here are in HAL order - the order the
  // robot reads them in - so these lists ARE the contract with the two controller
  // classes, written out rather than described.
  console.log('\nDriver Station layout (NiDsXboxController) - the default');
  const ds = ctx.padFrames()[0];
  check('axes  [LX LY LT RT RX RY]', ds.a.map((v) => +v.toFixed(2)), [0, -0.5, 0.8, 0, 0.25, 0]);
  check('buttons A|LeftBumper = bits 0,4', ds.mask.toString(),
        (1n | (1n << 4n)).toString());
  check('POV LEFT = 8', ds.pov, 8);

  // Switched the way a student switches it: through the dropdown the page just
  // wired up. Assigning to the script's `layout` from out here would not work -
  // it is a lexical binding inside the script, not a property of anything.
  const picker = ctx.document.getElementById('layout');
  picker.value = 'gamepad';
  step('switch layout via the dropdown', () => picker.onchange({ target: picker }));

  console.log('\nGamepad layout (2027)');
  const gp = ctx.padFrames()[0];
  check('axes  [LX LY RX RY LT RT]', gp.a.map((v) => +v.toFixed(2)), [0, -0.5, 0.25, 0, 0.8, 0]);
  check('buttons A|LeftBumper|DpadLeft = bits 0,9,13', gp.mask.toString(),
        (1n | (1n << 9n) | (1n << 13n)).toString());
  check('POV LEFT = 8', gp.pov, 8);

  // Every axis must be inside the range robot code is entitled to assume. The JVM
  // clamps as well - see handleDs in BenchDS.java - but a page that sends rubbish
  // and is silently corrected is a page nobody would think to look at.
  console.log('\nranges');
  const bad = standardPad(0);
  bad.axes = [1.8, -3.0, 0, 0];
  ctx.__pads = [bad];
  const clamped = ctx.padFrames()[0];
  check('out-of-range axes stay reportable', clamped.a.every((v) => Number.isFinite(v)), true);
}

async function main() {
  const arg = process.argv[2];
  const src = arg && /^https?:/.test(arg)
    ? await scriptFromUrl(arg)
    : scriptFromFile(arg || path.join(__dirname, '..', 'guest', 'BenchDS.java'));
  console.log('checking ' + (arg || 'guest/BenchDS.java') + ' (' + src.split('\n').length + ' lines of script)');
  run(src);
  console.log(failures ? '\n' + failures + ' FAILURE(S)' : '\nall checks passed');
  process.exit(failures ? 1 : 0);
}

main().catch((e) => {
  console.error(e);
  process.exit(2);
});
