// The Tuner X bench server: a Phoenix diagnostics server and an enable signal,
// with no robot program anywhere near either of them.
//
// WHY THIS FILE EXISTS
//
// Plug a CANivore into a laptop and Tuner X will show you every device on the
// bus and drive a motor from the Control tab, with no robot code and no Driver
// Station. That is not something the CANivore hardware does. CTRE actuators
// switch their output off unless they keep receiving an enable signal, and what
// supplies it there is Tuner X's own built-in CANivore USB server, which calls
// Unmanaged.feedEnable() for you the whole time Control is enabled.
//
// FEEDENABLE ALONE IS NOT ENOUGH HERE, AND THAT COST A BENCH SESSION TO LEARN.
//
// It is tempting to stop at feedEnable, because Phoenix's own AutoFeedEnable is a
// 100 Hz notifier whose entire body is:
//
//     if (RobotState.isEnabled()) Unmanaged.feedEnable(...)
//
//     javap -c -cp /opt/bench/run/robot.jar com.ctre.phoenix6.wpiutils.AutoFeedEnable
//
// which reads like proof that pressing Enable and calling feedEnable are the same
// act. They are not, and the device is the one that says so. Measured on this
// bench, against a Talon FX, with the WPILib HAL initialised:
//
//     feedEnable() only:          Unmanaged.getEnableState() == true
//                                 talon.getRobotEnable()     == Disabled
//     + DriverStationSim enabled: talon.getRobotEnable()     == Enabled
//
// So AutoFeedEnable is what the Java layer calls, not the whole of what reaches
// the wire: with the HAL up and its DriverStation saying disabled, the frame that
// goes out says disabled too, whatever the unmanaged feed thinks locally. The
// local flag being true while the motor stays dead is exactly the failure this
// comment exists to stop somebody rediscovering.
//
// Hence both, below: the sim DriverStation control word is written directly - the
// same word libhalsim_gui's Enable button writes, and the reason no GUI is needed
// to write it - and the unmanaged enable is fed as well. That also means an FRC
// LOCKED device is fine here, since a lock demands precisely the Driver Station
// enable this is supplying.
//
// WHAT IT DOES NOT DO
//
// It never commands a motor. It creates one CANcoder - a sensor, which has no
// output to command - purely because instantiating any CTRE device is what
// starts the diagnostics server and opens the bus. Every control request on the
// wire in this mode came from Tuner X.
//
// HOW IT IS RUN
//
// As a single-file source program: run-robot.sh hands it to `java` with the
// project's shadow jar on the classpath and the JDK compiles it in memory. That
// is why there is no build step and no jar for this file - and why the classpath
// is a jar built from the student's project even though not one line of their
// code runs. It is being used as a library bundle: the copy of Phoenix and
// WPILib that is known to match the natives staged beside it.

import com.ctre.phoenix6.CANBus;
import com.ctre.phoenix6.hardware.CANcoder;
import com.ctre.phoenix6.unmanaged.Unmanaged;
import org.wpilib.hardware.hal.HAL;
import org.wpilib.simulation.DriverStationSim;

public final class TunerServer {
  /** How often the enable is fed. Each feed is good for FEED_TIMEOUT_MS, so this
   *  is a fivefold margin against a slow scheduler in the VM. */
  private static final long FEED_PERIOD_MS = 20;
  /** How long one feed keeps the actuators alive - and so how long after this
   *  process dies before they switch their output off. */
  private static final int FEED_TIMEOUT_MS = 100;

  private static final long NANOS_PER_MIN = 60L * 1000L * 1000L * 1000L;

  /** The device that holds the bus open, kept in a static field on purpose. A
   *  local would be unreachable the moment the loop below stops mentioning it,
   *  and a collected device object is free to take the native registration - and
   *  therefore the diagnostics server's view of the bus - with it. A static
   *  field is a GC root, so it cannot. */
  private static CANcoder anchor;

  public static void main(String[] args) throws Exception {
    if (args.length < 1 || args[0].isEmpty()) {
      System.err.println("usage: TunerServer <bus-name> [arm-minutes]");
      System.exit(2);
    }
    final String busName = args[0];

    // 0 means "stay armed until it is stopped". Validated by the launcher too,
    // but this program can be run by hand and must never read a typo as
    // "forever".
    long armMinutes = 30;
    if (args.length > 1) {
      try {
        armMinutes = Long.parseLong(args[1]);
      } catch (NumberFormatException e) {
        System.err.println("   [FAIL] arm-minutes '" + args[1] + "' is not a whole number of minutes.");
        System.exit(2);
      }
      if (armMinutes < 0) {
        System.err.println("   [FAIL] arm-minutes cannot be negative.");
        System.exit(2);
      }
    }

    // Start diagnostics immediately rather than after Phoenix's usual settling
    // delay. On a robot that delay keeps the server out of the way of a program
    // trying to come up; here the server is the program.
    Unmanaged.setPhoenixDiagnosticsStartTime(0);

    // FATAL if this fails, and it did not used to be. The HAL was once here only
    // because Phoenix device constructors report usage through it and start a HAL
    // notifier; on that reading a refusal was survivable. It is not survivable now
    // that the enable itself is a HAL DriverStation control word: no HAL, no
    // enable, and the failure would be a bench that looks armed, says
    // enableState=true, and cannot move a motor. That is the worst outcome
    // available here, so it stops instead.
    if (!HAL.initialize(500, 0)) {
      System.err.println("   [FAIL] HAL.initialize returned false, so the DriverStation");
      System.err.println("          control word cannot be written - and that word is what");
      System.err.println("          actually enables the actuators. Refusing to pretend.");
      System.exit(1);
    }

    // The Enable button, without the button. libhalsim_gui writes this same
    // control word, and this bench has no display for it to open on - so this is
    // the only thing in the process that can enable an actuator. Written once
    // here so the state is already true before the bus opens, and again in the
    // loop below.
    DriverStationSim.setDsAttached(true);
    DriverStationSim.setEStop(false);
    DriverStationSim.setEnabled(true);
    DriverStationSim.notifyNewData();

    // Opening the bus and starting the diagnostics server are the same act: it is
    // instantiating a device that does both. A CANcoder rather than a TalonFX
    // deliberately - a sensor cannot be told to move, so no code path in this file
    // could put a motor in gear. Its ID need not match anything on your bus. CTRE
    // says as much about the device you declare to bring diagnostics up, and Tuner
    // X scans the bus itself rather than reading a device list from us.
    final CANBus bus = new CANBus(busName);
    anchor = new CANcoder(0, bus);

    // Phoenix prints "CANbus Connected: <bus>" from the native as it opens. THAT
    // line, not anything printed here, is the proof that the hardware natives are
    // loaded and a real bus is open - the simulator returns StatusCode.OK just as
    // happily. Give it a moment to land above the banner rather than through it.
    Thread.sleep(400);

    // Disarming on the way out is what this hook is for, but it is worth being
    // precise about what actually protects you, because it is not this hook. The
    // enable is a 100 ms lease: anything that stops this process - Ctrl-C, a
    // closed terminal, SIGKILL, the VM powering off, a JVM segfault - takes the
    // actuators down within a tenth of a second whether or not a line of Java
    // gets to run. The hook only makes the terminal say so.
    Runtime.getRuntime().addShutdownHook(new Thread(() -> {
      System.out.println("");
      System.out.println("   bus DISARMED - the enable stops here, output is off within "
          + FEED_TIMEOUT_MS + " ms");
      System.out.flush();
    }));

    System.out.println("");
    System.out.println("   ============================================================");
    System.out.println("   Tuner X bench server - no robot code is running");
    System.out.println("");
    System.out.println("     bus         " + busName + (bus.isNetworkFD() ? "  (CAN FD)" : ""));
    System.out.println("     Tuner X     127.0.0.1        (Phoenix diagnostics, TCP 1250)");
    System.out.println("     control     Tuner X -> your device -> Control -> ENABLED");
    if (armMinutes > 0) {
      System.out.println("     armed for   " + armMinutes + " minutes, then this exits on its own");
    } else {
      System.out.println("     armed for   AS LONG AS THIS RUNS - no time limit was set");
    }
    System.out.println("");
    System.out.println("   THE BUS IS ARMED. What Tuner X commands will move, with no");
    System.out.println("   Enable to press and no robot code deciding otherwise.");
    System.out.println("   Stop (Ctrl-C in a terminal) is the disarm.");
    System.out.println("   ============================================================");
    System.out.println("");
    System.out.flush();

    final long start = System.nanoTime();
    final long armNanos = armMinutes * NANOS_PER_MIN;
    long nextHeartbeat = NANOS_PER_MIN;
    boolean provedEnable = false;

    while (true) {
      // Re-asserted every pass rather than set once at startup. The control word
      // is shared mutable state inside the HAL and notifyNewData is what wakes
      // anything caching it; re-writing it costs nothing measurable and removes
      // the whole class of "something else set it back" from consideration.
      DriverStationSim.setEnabled(true);
      DriverStationSim.notifyNewData();
      Unmanaged.feedEnable(FEED_TIMEOUT_MS);
      final long elapsed = System.nanoTime() - start;

      // Both halves, printed once, and labelled for what they are. This line used
      // to print only the unmanaged flag, under the heading "Phoenix enable
      // state" - which read like proof that the actuators were live and was
      // nothing of the sort: it said true through an entire session in which the
      // device held itself disabled. The DriverStation half is the one that was
      // missing then, so it is the one shown first now.
      //
      // Neither is a promise about a DEVICE. The only thing that speaks for a
      // device is the device: talon.getRobotEnable(), or the motor turning.
      if (!provedEnable && elapsed > 300L * 1000L * 1000L) {
        provedEnable = true;
        System.out.println("   [ok]   DriverStation enabled: "
            + org.wpilib.driverstation.RobotState.isEnabled()
            + "   (this is the one the devices listen to)");
        System.out.println("   [ok]   unmanaged feed: " + Unmanaged.getEnableState()
            + "   (local flag only - true even when a device is refusing)");
        System.out.flush();
      }

      // The "n to go" line is skipped on the tick that IS the last one, where the
      // stop message two lines down says it better. Without this the final minute
      // of every run reads "armed 1 min, 0 to go" immediately followed by the
      // window expiring, which is the same fact told twice in two voices.
      if (elapsed >= nextHeartbeat && !(armMinutes > 0 && elapsed >= armNanos)) {
        nextHeartbeat += NANOS_PER_MIN;
        final long upMin = elapsed / NANOS_PER_MIN;
        if (armMinutes > 0) {
          System.out.println("   armed " + upMin + " min, " + (armMinutes - upMin) + " to go");
        } else {
          System.out.println("   armed " + upMin + " min (no limit)");
        }
        System.out.flush();
      }

      // Stopping is the safe direction, so the window expiring is a real exit
      // rather than "stop feeding and idle": a process left up with a stale enable
      // is a terminal that looks armed and is not, which is the one state nobody
      // could read off the screen.
      if (armMinutes > 0 && elapsed >= armNanos) {
        System.out.println("");
        System.out.println("   the " + armMinutes + " minute arm window is up - stopping.");
        System.out.println("   Run the bench again if you are not finished.");
        System.out.flush();
        return;
      }

      Thread.sleep(FEED_PERIOD_MS);
    }
  }
}
