// Bench auto: drives the Arm through the real Mechanism/Command path against live
// hardware. Nothing in canable-bench loads this file - it is on no classpath and no
// script copies it anywhere. You copy it into a robot project by hand, and that
// deliberate act is the only interlock it has, so it is worth knowing what it does
// before you perform it.
//
// WHERE IT GOES
//   src/main/java/first/robot/opmode/BenchAuto.java, in the workshop robot project.
//   The 2027 framework registers @Autonomous classes that live in the same package as
//   your Robot subclass or below it - Robot is in first.robot, so first.robot.opmode
//   qualifies - which means copying this file in is the whole install and deleting it
//   is the whole uninstall. Nothing has to be registered anywhere.
//
//   It is written against THIS project: it wants a Robot with a public arm field whose
//   runSlow() and stop() return Commands. On any other project it is a template to
//   adapt rather than a drop-in, and a mismatch surfaces as an ordinary Windows build
//   error, not as anything subtle.
//
// WHAT SETS IT OFF
//   The disabled->enabled edge, and nothing else. About 0.1 s after Enable it schedules
//   arm.runSlow() - a hold at 3.0 V on the Talon FX at CAN 31 - and 0.6 s later cancels
//   that and schedules arm.stop().
//
//   Picking it out of the OpMode list does nothing on its own, and picking it while the
//   robot is ALREADY enabled does nothing either. That is a fix, not a given; the
//   comment on start() below explains what the obvious version of this file did instead
//   and why it was unsafe. If the copy in your project has no start() method, it is the
//   old version - replace it.
//
//   Every Enable runs the pulse again. While this entry is selected, Enable always
//   means 3 V, so select a different OpMode when you are done.
//
//   Enable is a cheap input. The cheapest other way to move this arm is a controller
//   on the browser driver station and a trigger deliberately pulled (SETUP.md section 5 also has a
//   setJoystickAxis route that needs no pad, but it needs you to write the code first);
//   this costs one click on the button whose entire job is to be clicked. That is why
//   the OpMode is named MOVES ARM rather than something tidy - in a dropdown it would
//   otherwise look exactly like a "My Auto" whose periodic() is empty.
//
// BEFORE YOU ENABLE IT
//   Unload the mechanism and let it swing free over its whole travel. 3.0 V is not a
//   nudge on a geared arm; runSlow() is open-loop VoltageOut, so nothing is watching
//   where the arm is and no soft limit stops it at the end of travel; and arm.stop()
//   does not HOLD - Arm configures the Talon Coast so it is easy to move by hand, which
//   also means gravity gets whatever the motor just handed it. The hazard outlasts the
//   0.6 s.
//
//   canable-bench's SETUP.md carries the same warning in prose, plus the note about
//   bench-supply current: the 1-2 A limit that is plenty for a device to boot and talk
//   is not enough for one to turn.
package first.robot.opmode;

import first.robot.Robot;
import org.wpilib.command3.Command;
import org.wpilib.command3.Scheduler;
import org.wpilib.opmode.Autonomous;
import org.wpilib.opmode.PeriodicOpMode;

@Autonomous(
    name = "MOVES ARM - Bench Test",
    group = "Bench",
    description = "Pushes the arm at 3.0 V for 0.6 s on the Enable edge. Unload it first.",
    textColor = "#FFFFFF",
    backgroundColor = "#8B0000")
public class BenchAuto extends PeriodicOpMode {
  private final Robot robot;
  private int n = 0;
  private boolean armed = false;
  private Command holding;

  public BenchAuto(Robot robot) {
    this.robot = robot;
    System.out.println("### BENCH auto constructed - selecting it moves nothing.");
    System.out.println("### BENCH arms on disabled->enabled. Already enabled? Disable first.");
  }

  // The pulse arms here and nowhere else, and that is the whole shape of this file.
  // periodic() is NOT enable-gated on WPILib 2027 alpha-6, whatever the framework javadoc
  // says: OpModeRobot.loopFunc registers m_currentOpMode::periodic inside the "the
  // selection changed" branch, and the callback queue then runs it every loop with no
  // check on enable state anywhere. So the obvious version of this file - a bare tick
  // counter in periodic() - started counting the instant you picked this entry out of the
  // list. Selected while disabled, the whole 0.6 s window burned off before a hand could
  // reach Enable and the test silently did nothing; selected while ALREADY enabled, the
  // arm got 3.0 V with no button press at all. start() is the one callback the framework
  // reserves for the disabled->enabled transition, so gating on it makes Enable the real
  // trigger and makes both of those orderings safe.
  @Override
  public void start() {
    n = 0;
    armed = true;
    System.out.println("### BENCH ARMED by Enable - 3.0 V on CAN 31 in ~0.1 s");
  }

  @Override
  public void periodic() {
    if (!armed) {
      return;
    }
    int t = n++;
    if (t == 5) {
      System.out.println("### BENCH scheduling arm.runSlow()  [3.0 V]");
      holding = robot.arm.runSlow();
      var res = Scheduler.getDefault().schedule(holding);
      System.out.println("### BENCH schedule result = " + res);
    }
    if (t == 35) { // ~0.6 s at 50 Hz
      System.out.println("### BENCH cancelling and scheduling arm.stop()");
      neutral();
      // One pulse per Enable, not one per selection. Disarming here stops the counter,
      // and the next disabled->enabled edge calls start() again and runs it again. The
      // framework keeps this same object across an enable/disable cycle - loopFunc only
      // closes an OpMode when the SELECTION changes - so a permanent fired-once latch
      // would instead make every later Enable a silent no-op, and re-running would mean
      // switching to another OpMode and back, which nobody would guess. A test that can
      // only be run once is not worth having on a bench. The price is that Enable always
      // means 3 V while this entry is selected, which is what the OpMode name is for.
      armed = false;
    }
  }

  // A disable, or a switch to another OpMode, can land anywhere inside the window.
  // Without this the runSlow() hold would still be scheduled with the counter frozen
  // short of t == 35, so the next Enable would push 3 V with nothing left to ever stop
  // it. end() runs inline on the robot loop thread - OpModeRobot.loopFunc calls it
  // directly, despite the "asynchronously" in the framework javadoc - so touching the
  // scheduler from here is safe.
  @Override
  public void end() {
    if (!armed && holding == null) {
      return; // never armed, or the pulse already finished and left arm.stop() holding
    }
    armed = false;
    neutral();
    System.out.println("### BENCH disarmed - arm.stop() scheduled");
  }

  // Cancel the 3 V hold if one is live and put an explicit stop in its place, so the Arm
  // always has an owner rather than being left to a control-frame timeout. It does not
  // brake: the Talon is configured Coast.
  private void neutral() {
    if (holding != null) {
      Scheduler.getDefault().cancel(holding);
      holding = null;
    }
    Scheduler.getDefault().schedule(robot.arm.stop());
  }
}
