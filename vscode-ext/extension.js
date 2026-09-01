// CANable Bench - three commands in the WPILib command palette.
//
// WHY THIS EXISTS
//
// A student in a workshop should not have to open a terminal and type a path to
// run their code against real hardware. WPILib already gives them "Build Robot
// Code", "Simulate Robot Code" and "Hardware Simulate Robot Code"; this adds
// "CAN Simulate Robot Code" beside them, under the same WPILib category, so it
// sorts with the commands they already know.
//
// HOW IT RUNS THINGS
//
// In an ordinary integrated terminal, not a task and not a background process.
// That is deliberate: run-bench.ps1 is interactive. It streams the bring-up,
// hands you a Simulation GUI, and Ctrl-C in that terminal is the CLEAN way to
// stop the robot - the one that lets the JVM run its shutdown hooks so Phoenix
// commands neutral before the bus closes. A task runner would hide the output
// and give the student no obvious way to stop.
//
// Arguments go through `shellArgs` as an ARRAY. VS Code quotes each element, so
// a project path with spaces survives; building one command string by hand and
// hoping is how that breaks.

const vscode = require('vscode');
const fs = require('fs');
const path = require('path');

/**
 * Where the bench lives. The setting wins if set; otherwise the path the
 * installer recorded next to this file. Two sources rather than one because the
 * recorded path goes stale if somebody moves the bench folder, and a student
 * should be able to fix that from Settings rather than by editing a file inside
 * an extension directory.
 */
function benchRoot(context) {
  const configured = vscode.workspace.getConfiguration('canableBench').get('path');
  if (configured && String(configured).trim()) {
    return String(configured).trim();
  }
  try {
    const recorded = fs.readFileSync(path.join(context.extensionPath, 'bench-path.txt'), 'utf8').trim();
    if (recorded) {
      return recorded;
    }
  } catch (err) {
    // No recorded path. Falls through to the error below, which tells the reader
    // what to do about it.
  }
  return null;
}

function run(context, extraArgs, terminalName) {
  const folders = vscode.workspace.workspaceFolders;
  if (!folders || folders.length === 0) {
    vscode.window.showErrorMessage('CAN bench: open your robot project folder first.');
    return;
  }
  const cwd = folders[0].uri.fsPath;

  // Say it here, in a sentence, rather than letting the script fail three steps
  // in with something that reads like a bench problem.
  if (!fs.existsSync(path.join(cwd, 'build.gradle'))) {
    vscode.window.showErrorMessage(
      'CAN bench: no build.gradle in ' + cwd + ' - open the robot project folder itself, not its parent.');
    return;
  }

  const root = benchRoot(context);
  if (!root) {
    vscode.window.showErrorMessage(
      'CAN bench: I do not know where canable-bench is. Set "canableBench.path" in Settings to the ' +
      'folder containing run-bench.ps1.');
    return;
  }
  const script = path.join(root, 'run-bench.ps1');
  if (!fs.existsSync(script)) {
    vscode.window.showErrorMessage(
      'CAN bench: no run-bench.ps1 at ' + script + '. The bench may have moved; fix "canableBench.path" in Settings.');
    return;
  }

  // -NoExit so the window stays after the run ends. The last two lines of a
  // smoke test are the whole point of having run it, and a terminal that closes
  // on exit would take them with it.
  const shellArgs = ['-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script, '-Project', cwd]
    .concat(extraArgs);

  const terminal = vscode.window.createTerminal({
    name: terminalName,
    shellPath: 'powershell.exe',
    shellArgs: shellArgs,
    cwd: cwd
  });
  terminal.show();
}

function activate(context) {
  context.subscriptions.push(
    // No -Controller variant. Gamepads are streamed in by default now, and a
    // second near-identical entry in the palette was a choice nobody could make
    // usefully - the two differed only in whether the thing you already plugged
    // in would work. If there is no pad, run-bench.ps1 says so and carries on.
    //
    // No -Pads variant either, and for a sharper reason: the default already
    // creates one virtual pad per controller that is plugged in. -Pads only
    // exists for the session where the controllers have not arrived yet, which
    // is a decision about the room rather than about the code, and it belongs in
    // the terminal where whoever made it can see what they asked for.
    vscode.commands.registerCommand('canableBench.simulate', function () {
      run(context, [], 'CAN Simulate');
    }),
    // Tuner X with no robot program. It is a separate entry rather than a prompt
    // on the first one because it is a different job, not a different setting:
    // nothing of yours is built, nothing of yours runs, and the bus comes up
    // ARMED so that Tuner X's Control tab can drive a device with no Enable
    // anywhere to press. The title says "bus armed" for that reason - a palette
    // entry is the last thing read before this happens, and the arming is the
    // part that has to survive being skim-read.
    //
    // -ArmMinutes is deliberately not offered here. The default is 30 minutes
    // and the only reason to change it is to make it longer or unlimited, which
    // is a decision about how long a live bus sits unattended in a room - not
    // one to make from a command palette with no context on screen. The terminal
    // takes the flag for anyone who really wants it.
    vscode.commands.registerCommand('canableBench.tunerOnly', function () {
      run(context, ['-TunerOnly'], 'CAN Bench Tuner X');
    }),
    vscode.commands.registerCommand('canableBench.smokeTest', function () {
      run(context, ['-SmokeTest'], 'CAN Bench smoke test');
    })
  );
}

function deactivate() {
  // Nothing to tear down. The terminals are owned by VS Code, and a running
  // robot is deliberately NOT killed when the extension unloads: closing a
  // window is not a request to stop hardware. Ctrl-C in the terminal is.
}

module.exports = { activate: activate, deactivate: deactivate };
