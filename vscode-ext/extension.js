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
// It opens the CANable Bench app (canable-bench.exe, beside run-bench.ps1) with
// the project folder and the mode on its command line, and the app starts the
// run at once. The app is where the log streams, where the Stop button is - the
// clean stop that lets the JVM run its shutdown hooks so Phoenix commands
// neutral before the bus closes - and where the guest is managed. One window for
// every way of starting the bench, rather than a terminal here and a window
// there.
//
// If the app is missing - a bare clone of the repository rather than an install -
// it falls back to what it did before: run-bench.ps1 in an integrated terminal,
// where Ctrl-C is the clean stop.

const vscode = require('vscode');
const fs = require('fs');
const path = require('path');
const child_process = require('child_process');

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

function run(context, appFlag, scriptArgs, terminalName) {
  const folders = vscode.workspace.workspaceFolders;
  if (!folders || folders.length === 0) {
    vscode.window.showErrorMessage('CAN bench: open your robot project folder first.');
    return;
  }
  const cwd = folders[0].uri.fsPath;

  // Say it here, in a sentence, rather than letting the bench fail three steps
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
      'folder containing canable-bench.exe.');
    return;
  }

  const app = path.join(root, 'canable-bench.exe');
  if (fs.existsSync(app)) {
    // Detached, so closing VS Code does not take a running robot with it: closing
    // an editor is not a request to stop hardware. The app's Stop button is.
    const child = child_process.spawn(app, ['--project', cwd, appFlag], {
      cwd: root,
      detached: true,
      stdio: 'ignore',
      windowsHide: false
    });
    child.on('error', function (err) {
      vscode.window.showErrorMessage('CAN bench: could not start ' + app + ' - ' + err.message);
    });
    child.unref();
    return;
  }

  // No app: a clone, not an install. The terminal is still a perfectly good way
  // to run the bench, it is just not the student-facing one.
  const script = path.join(root, 'run-bench.ps1');
  if (!fs.existsSync(script)) {
    vscode.window.showErrorMessage(
      'CAN bench: neither canable-bench.exe nor run-bench.ps1 is at ' + root + '. The bench may have moved; fix "canableBench.path" in Settings.');
    return;
  }
  // -NoExit so the window stays after the run ends. The last two lines of a
  // smoke test are the whole point of having run it, and a terminal that closes
  // on exit would take them with it. Arguments go through `shellArgs` as an
  // ARRAY. VS Code quotes each element, so a project path with spaces survives.
  const shellArgs = ['-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', script, '-Project', cwd]
    .concat(scriptArgs);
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
    // No arguments, and no near-identical second entry for controllers. The
    // driver station opens in a browser tab and reads whatever gamepads that tab
    // can see, so there is no setting to get wrong and nothing to choose between
    // in a palette. If no pad is plugged in, the page says so and Enable still
    // works.
    vscode.commands.registerCommand('canableBench.simulate', function () {
      run(context, '--run', [], 'CAN Simulate');
    }),
    // Tuner X with no robot program. It is a separate entry rather than a prompt
    // on the first one because it is a different job, not a different setting:
    // nothing of yours is built, nothing of yours runs, and the bus comes up
    // ARMED so that Tuner X's Control tab can drive a device with no Enable
    // anywhere to press. The title says "bus armed" for that reason - a palette
    // entry is the last thing read before this happens, and the arming is the
    // part that has to survive being skim-read. The app asks once more before it
    // arms, with the same words.
    vscode.commands.registerCommand('canableBench.tunerOnly', function () {
      run(context, '--tuner-only', ['-TunerOnly'], 'CAN Bench Tuner X');
    }),
    vscode.commands.registerCommand('canableBench.smokeTest', function () {
      run(context, '--smoke-test', ['-SmokeTest'], 'CAN Bench smoke test');
    })
  );
}

function deactivate() {
  // Nothing to tear down. The app is its own process, and a running robot is
  // deliberately NOT killed when the extension unloads: closing a window is not
  // a request to stop hardware. The Stop button is.
}

module.exports = { activate: activate, deactivate: deactivate };
