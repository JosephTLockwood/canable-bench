// Bench auto: drives the Arm through the real Mechanism/Command path against live hardware.
package first.robot.opmode;

import first.robot.Robot;
import org.wpilib.command3.Command;
import org.wpilib.command3.Scheduler;
import org.wpilib.opmode.Autonomous;
import org.wpilib.opmode.PeriodicOpMode;

@Autonomous(name = "Bench Arm Test", group = "Bench")
public class BenchAuto extends PeriodicOpMode {
  private final Robot robot;
  private int n = 0;
  private Command holding;

  public BenchAuto(Robot robot) {
    this.robot = robot;
    System.out.println("### BENCH auto constructed");
  }

  @Override
  public void periodic() {
    int t = n++;
    if (t == 5) {
      System.out.println("### BENCH scheduling arm.runSlow()  [3.0 V]");
      holding = robot.arm.runSlow();
      var res = Scheduler.getDefault().schedule(holding);
      System.out.println("### BENCH schedule result = " + res);
    }
    if (t == 35) { // ~0.6 s at 50 Hz
      System.out.println("### BENCH cancelling and scheduling arm.stop()");
      if (holding != null) {
        Scheduler.getDefault().cancel(holding);
      }
      Scheduler.getDefault().schedule(robot.arm.stop());
    }
  }
}
