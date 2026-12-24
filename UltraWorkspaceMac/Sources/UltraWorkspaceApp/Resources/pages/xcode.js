const POLL = 1500;
let buttons = [], pending = false, noticeUntil = 0, pickingProject = false, projectPage = 0, pickingTests = false, testPage = 0;
const TEST_HOLD_MS = 550;
let testTouch = null, testPlanCommand = null, singleTestPage = 0;
const selections = new Map();

function availableTests(d) {
  const choices = d.testChoices || [];
  return choices.length ? choices : [{title: 'Default Tests', command: 'test'}];
}

function findTest(d, command) {
  const catalogs = d.testCatalogs || {};
  const plans = availableTests(d);
  return plans.find(test => test.command === command) ||
    plans.reduce((match, plan) => match || (catalogs[plan.command] && catalogs[plan.command].tests.find(test => test.command === command)), undefined);
}

function selectionKey(d) {
  return 'xcode-test:' + JSON.stringify([d.project, d.scheme, d.destination,
    availableTests(d).map(test => test.command).sort()]);
}

function selectedTest(d) {
  const key = selectionKey(d);
  let command = selections.get(key);
  if (command === undefined) {
    try { command = localStorage.getItem(key) || ''; } catch (_) { command = ''; }
    selections.set(key, command);
  }
  return findTest(d, command);
}

function selectTest(d, command) {
  if (!findTest(d, command)) return;
  const key = selectionKey(d);
  selections.set(key, command);
  try { localStorage.setItem(key, command); } catch (_) {}
}

function openTestPicker() {
  testPage = 0;
  testPlanCommand = null;
  pickingTests = true;
}

function openPlanTests(command) {
  testPlanCommand = command;
  singleTestPage = 0;
  submit('list-' + command);
}

function tapTests() {
  const selected = D && selectedTest(D);
  if (selected) submit(selected.command);
  else openTestPicker();
}

function widthText(value, width, size, weight) {
  g.font = weight + ' ' + size + 'px Roboto, Helvetica, sans-serif';
  let text = value || '';
  if (g.measureText(text).width <= width) return text;
  while (text && g.measureText(text + '…').width > width) text = text.slice(0, -1);
  return text + '…';
}

function drawButton(x, label, command, enabled, primary = false, w = 196, y = 190, h = 66) {
  rr(x, y, w, h, 14, enabled ? (primary ? '#7dd3fc' : '#303b4f') : '#202735');
  txt(widthText(label, w - 20, 20, '700'), x + w / 2, y + h / 2 + 7, 20, enabled ? (primary ? '#102032' : '#eff6ff') : '#718096', 'center', '700');
  if (enabled) buttons.push({x,y,w,h,command});
}

async function submit(command) {
  if (pending || Date.now() - okAt > 8000) return;
  pending = true;
  try {
    const response = await act('/xcode/cmd/' + command);
    if (!response || !response.ok) noticeUntil = Date.now() + 3000;
    await poll();
  } finally { pending = false; }
}

function renderProjects(d) {
  const entries = d.recent || [];
  const visible = entries.slice(projectPage * 3, projectPage * 3 + 3);
  txt('Recent Projects', 32, 54, 32, '#f3f7ff', 'left', '700');
  visible.forEach((project, index) => {
    const x = 32 + index * 456;
    drawButton(x, project.name + '  /  ' + project.scheme, 'project-' + project.id,
      !pending, false, 440, 82, 72);
    txt(widthText(project.destination, 420, 19, '400'), x + 12, 181, 19, '#aabbd0');
  });
  if (!visible.length) txt('Choose a project under Apps → Xcode Build & Test on the Mac.', 32, 132, 23, '#aabbd0');
  drawButton(32, 'Close', 'close-projects', true);
  if (projectPage > 0) drawButton(242, 'Previous', 'previous-projects', true);
  if ((projectPage + 1) * 3 < entries.length) drawButton(452, 'More', 'next-projects', true);
}

function renderTests(d) {
  const plans = availableTests(d);
  const plan = plans.find(test => test.command === testPlanCommand);
  const catalog = plan && (d.testCatalogs || {})[plan.command];
  const tests = plan ? (catalog && !catalog.message && !d.busy && !pending ? catalog.tests : []) : plans;
  const selected = selectedTest(d);
  const page = Math.min(plan ? singleTestPage : testPage, Math.max(0, Math.ceil(tests.length / 3) - 1));
  txt(widthText(plan ? plan.title : 'Choose Tests', 1345, 32, '700'), 32, 54, 32, '#f3f7ff', 'left', '700');
  const ready = d.state !== 'running' && d.state !== 'cancelling' && !d.busy && !pending;
  tests.slice(page * 3, page * 3 + 3).forEach((test, index) => {
    const x = 32 + index * 456;
    drawButton(x, test.title, 'select-' + test.command, ready, !!selected && test.command === selected.command, 440, 82, 72);
    if (test.identifier) txt(widthText(test.identifier.split('/').slice(0, -1).join(' / '), 420, 19, '400'), x + 12, 181, 19, '#aabbd0');
  });
  if (plan && (!ready || !tests.length)) {
    const message = Date.now() < noticeUntil ? 'Could not request the test list.' :
      (!ready ? 'Finding individual tests…' : (catalog && catalog.message) || 'No individual tests available.');
    txt(widthText(message, 1345, 23, '400'), 32, 130, 23, '#aabbd0');
  } else if (!plan && plans.some(test => test.command.startsWith('test-'))) {
    txt('Hold a plan to see its individual tests.', 32, 181, 19, '#aabbd0');
  }
  drawButton(32, plan ? 'Back' : 'Close', plan ? 'back-to-plans' : 'close-tests', true);
  if (plan) drawButton(662, 'Close', 'close-tests', true);
  drawButton(982, 'Run All Tests', 'test-all', ready);
  drawButton(1192, 'Run Tests', 'run-selected-tests', ready && selected, true);
  if (page > 0) drawButton(242, 'Previous', 'previous-tests', true);
  if ((page + 1) * 3 < tests.length) drawButton(452, 'More', 'next-tests', true);
}

function render(d) {
  buttons = [];
  g.fillStyle = '#131b29'; g.fillRect(0, 0, 1424, 280);
  if (pickingTests) { renderTests(d); return; }
  if (pickingProject) { renderProjects(d); return; }
  const labels = { idle:'Ready', running:'Running', passed:'Passed', failed:'Failed', cancelling:'Cancelling', cancelled:'Cancelled' };
  const accent = { idle:'#7dd3fc', running:'#7dd3fc', passed:'#86efac', failed:'#fca5a5', cancelled:'#fcd34d' };
  txt('Xcode Build & Test', 32, 43, 23, '#7dd3fc', 'left', '700');
  const label = d.configured ? d.project + '  /  ' + d.scheme : 'Choose a project in Deckhand';
  txt(widthText(label, 1000, 36, '700'), 32, 96, 36, '#f3f7ff', 'left', '700');
  const destination = d.configured ? d.destination : 'On the Mac, open Apps → Xcode Build & Test.';
  txt(widthText(destination, 1000, 20, '400'), 32, 128, 20, '#aabbd0');
  if (d.configured && d.canTest !== false) {
    const selection = selectedTest(d);
    const title = selection ? 'Tests: ' + selection.title + '  ·  Hold Tests to change' : 'Tests: choose a test plan';
    txt(widthText(title, 1000, 17, '400'), 32, 153, 17, '#7dd3fc');
  }
  rr(1052, 20, 338, 115, 16, '#202d40');
  const action = d.action ? d.action[0].toUpperCase() + d.action.slice(1) + ' · ' : '';
  const completed = d.completed || '';
  const status = d.action === 'run' && d.state === 'passed' ? 'Run executed' : action + (labels[d.state] || 'Ready');
  txt(status, 1076, completed ? 53 : 62, 25, accent[d.state] || '#7dd3fc', 'left', '700');
  const seconds = d.elapsed || 0;
  txt(Math.floor(seconds / 60) + 'm ' + String(seconds % 60).padStart(2, '0') + 's', 1076, completed ? 84 : 105, 22, '#c5d5e8');
  if (completed) txt(widthText(completed, 290, 18, '400'), 1076, 113, 18, '#aabbd0');
  const detail = Date.now() < noticeUntil ? 'Action unavailable. Check Deckhand on the Mac.' : d.detail || '';
  if (detail) txt(widthText(detail, 1345, 16, '400'), 32, 177, 16, d.state === 'failed' ? '#fca5a5' : '#c5d5e8');

  const running = d.state === 'running' || d.state === 'cancelling';
  const ready = d.configured && !running && !d.busy && !pending;
  const row = [['Projects', 'projects', !running && !d.busy && !pending]];
  if (running && (d.action === 'build' || d.action === 'test')) {
    row.push(['Cancel', 'cancel', d.state === 'running' && !pending]);
  } else {
    row.push(['Build', 'build', ready]);
    if (d.canTest !== false) row.push(['Tests', 'tests', ready]);
  }
  if (d.canStop) {
    row.push(['Stop', 'stop', ready], ['Relaunch', 'relaunch', ready, true],
      ['Screenshot', 'screenshot', ready]);
  } else {
    row.push(['Run', 'run', ready, true]);
  }
  if (d.canJump) row.push(['Jump to Error', 'jump', !pending]);
  row.push(['Open Result', 'result', d.hasReport && !pending]);
  const width = Math.min(196, Math.floor((1360 - (row.length - 1) * 12) / row.length));
  row.forEach(([label, command, enabled, primary], i) =>
    drawButton(32 + i * (width + 12), label, command, enabled, primary, width));
}

function buttonAt(event) {
  const bounds = c.getBoundingClientRect();
  const x = (event.clientX - bounds.left) * 1424 / bounds.width;
  const y = (event.clientY - bounds.top) * 280 / bounds.height;
  return buttons.find(b => x >= b.x && x < b.x+b.w && y >= b.y && y < b.y+b.h);
}

function clearTestTouch() {
  const touch = testTouch;
  if (touch) clearTimeout(touch.timer);
  testTouch = null;
  return touch;
}

// Handle Tests on touch events so the release of a long press cannot
// generate a click on the picker that has just opened.
c.addEventListener('touchstart', event => {
  const point = event.changedTouches[0];
  const button = point && buttonAt(point);
  const command = button && button.command;
  const isPlan = command && pickingTests && !testPlanCommand && command.startsWith('select-test-');
  if ((command !== 'tests' && !isPlan) || event.touches.length !== 1) {
    clearTestTouch();
    return;
  }
  event.preventDefault();
  if (window.Deckhand && typeof window.Deckhand.claimLongPress === 'function') window.Deckhand.claimLongPress();
  const touch = {id: point.identifier, x: point.clientX, y: point.clientY, held: false, command};
  testTouch = touch;
  touch.timer = setTimeout(() => {
    if (testTouch !== touch) return;
    touch.held = true;
    if (isPlan) openPlanTests(command.slice(7));
    else openTestPicker();
  }, TEST_HOLD_MS);
}, {passive: false});

c.addEventListener('touchmove', event => {
  if (!testTouch) return;
  const point = Array.from(event.changedTouches).find(touch => touch.identifier === testTouch.id);
  if (!point) return;
  event.preventDefault();
  if (Math.hypot(point.clientX - testTouch.x, point.clientY - testTouch.y) > 18) clearTestTouch();
}, {passive: false});

c.addEventListener('touchend', event => {
  if (!testTouch) return;
  const point = Array.from(event.changedTouches).find(touch => touch.identifier === testTouch.id);
  if (!point) return;
  event.preventDefault();
  const touch = clearTestTouch();
  const button = buttonAt(point);
  if (touch.held || !button || button.command !== touch.command) return;
  if (touch.command === 'tests') tapTests();
  else if (D) selectTest(D, touch.command.slice(7));
}, {passive: false});

c.addEventListener('touchcancel', clearTestTouch);
c.addEventListener('contextmenu', event => event.preventDefault());

c.addEventListener('click', event => {
  const button = buttonAt(event);
  if (!button) return;
  if (button.command === 'projects') { pickingProject = true; projectPage = 0; }
  else if (button.command === 'tests') tapTests();
  else if (button.command === 'close-tests') pickingTests = false;
  else if (button.command === 'back-to-plans') testPlanCommand = null;
  else if (button.command.startsWith('select-test')) { if (D) selectTest(D, button.command.slice(7)); }
  else if (button.command === 'test-all') { pickingTests = false; submit(button.command); }
  else if (button.command === 'run-selected-tests') {
    const selection = D && selectedTest(D);
    if (!selection) return;
    pickingTests = false;
    submit(selection.command);
  }
  else if (button.command === 'previous-tests') { if (testPlanCommand) singleTestPage--; else testPage--; }
  else if (button.command === 'next-tests') { if (testPlanCommand) singleTestPage++; else testPage++; }
  else if (button.command === 'close-projects') pickingProject = false;
  else if (button.command === 'previous-projects') projectPage--;
  else if (button.command === 'next-projects') projectPage++;
  else {
    if (button.command.startsWith('project-')) pickingProject = false;
    submit(button.command);
  }
});

function frame() { if (D) render(D); setTimeout(frame, 150); }
