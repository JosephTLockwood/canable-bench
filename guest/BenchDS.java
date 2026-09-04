// A Driver Station with no window: Enable, OpMode and the gamepads, served to a
// browser out of the same JVM that is running the robot.
//
// WHY THIS FILE EXISTS
//
// Enable and OpMode selection live in the WPILib Simulation GUI and, in the 2027
// alpha, nowhere else. SETUP.md "Why there is no Driver Station shortcut" has the
// measurements: libhalsim_ds_socket registers itself and then creates no thread
// and binds no port, and the DS protocol it would have spoken carries no OpMode
// anyway. So on a machine where the GUI cannot open - a headless VM, which is the
// whole point of the school-computer edition - there is no Enable at all, and a
// bench that cannot be enabled is a bench that reads sensors.
//
// The GUI's Enable button is not doing anything privileged. It writes one 64-bit
// HAL control word (org.wpilib.hardware.hal.ControlWord: 56 bits of OpMode hash,
// two bits of RobotMode, then enabled, e-stop, FMS-attached, DS-attached) and
// calls notifyNewData. TunerServer.java already writes that word to arm a bus with
// no robot at all. This file writes the same word, adds the OpMode and the
// joysticks, and puts the buttons on a web page instead of in a window - so the
// user interface travels over a TCP port, which is the one thing that crosses out
// of a VM for free.
//
// It is NOT a Driver Station in the FRC sense. It speaks no DS protocol, talks to
// no roboRIO or SystemCore, and only ever writes to the simulation HAL inside its
// own process. It is the GUI's Enable button, unbundled from the GUI.
//
// HOW IT IS RUN
//
// As a single-file source program, exactly like TunerServer.java: run-robot.sh
// hands it to `java` with the student's shadow jar on the classpath and the JDK
// compiles it in memory. There is no build step and no artefact, so the thing that
// runs is always the thing in this repository.
//
// Unlike TunerServer.java, this one does run the student's code. It brings the HAL
// up, starts the web server, and then calls the jar's own Main-Class through
// reflection - so the robot program runs in this JVM, under this driver station,
// with `-cp` rather than `-jar`. That ordering is deliberate and load-bearing: the
// OpMode options callback has to be registered before the robot publishes its
// OpModes, or the first publish is missed and the dropdown stays empty until
// something else republishes it.
//
// WHAT HOLDS THE ENABLE UP
//
// A heartbeat from the page, and nothing else. The browser POSTs to /ds fifty
// times a second while enabled; if 400 ms go by with no beat the control loop
// disables and centres every joystick, and it does not matter why the beats
// stopped - laptop asleep, tab closed, Wi-Fi dropped, browser crashed, student
// walked off. The page also disables on its way out (pagehide) and when it stops
// being visible, because a driver station you cannot see is one you are not
// driving; that is the same rule the real FRC Driver Station applies when its
// window loses focus.
//
// Three independent things therefore stop a motor here, and only the first is
// code in this file:
//
//   1. the heartbeat watchdog below, at 400 ms;
//   2. the Phoenix enable lease - Unmanaged.feedEnable is good for 100 ms, so
//      anything that stops this process at all takes the actuators down within a
//      tenth of a second, with no Java needing to run;
//   3. the shutdown hook, which disables on Ctrl-C so the terminal says so.
//
// SAFETY COMMANDS ARE NEVER GATED
//
// Enable is owned: whichever page most recently pressed it holds it, and heartbeats
// from any other tab are ignored so a stale second tab cannot keep a bus armed
// behind your back. Disable and E-stop are the opposite - any client, any time, no
// ownership check, because the one thing a second tab must always be able to do is
// stop the robot.
import com.ctre.phoenix6.unmanaged.Unmanaged;
import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.RandomAccessFile;
import java.lang.reflect.Method;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.concurrent.Executors;
import java.util.jar.JarFile;
import java.util.jar.Manifest;
import org.wpilib.hardware.hal.HAL;
import org.wpilib.hardware.hal.OpModeOption;
import org.wpilib.hardware.hal.RobotMode;
import org.wpilib.hardware.hal.simulation.DriverStationDataJNI;
import org.wpilib.simulation.DriverStationSim;

public final class BenchDS {

  // ----------------------------------------------------------------- timing --

  /** How often the control word and the joysticks are written. 50 Hz is the rate
   *  a real Driver Station sends at, and the rate the page streams pads at. */
  private static final long DS_PERIOD_MS = 20;

  /** How long one Unmanaged.feedEnable keeps CTRE actuators alive, and so how long
   *  after this process dies before their output switches off. Same lease
   *  TunerServer.java takes, for the same reason: it is the one protection that
   *  needs no code of ours to run. */
  private static final int FEED_TIMEOUT_MS = 100;

  /** How long the enable survives silence from the page. Twenty missed beats at
   *  50 Hz, which is loose enough that a garbage collection or a slow emulated
   *  vCPU cannot disarm a bench mid-drive, and tight enough that a closed laptop
   *  lid is a stopped robot before anyone has taken a step. */
  private static final long HEARTBEAT_TIMEOUT_MS = 400;

  /** Joysticks the HAL will accept. DriverStationBackend throws
   *  IllegalArgumentException outside 0-5 ("Joystick index is out of range,
   *  should be 0-5"), so this is the hardware limit rather than a policy. */
  private static final int STICKS = 6;

  /**
   * Axes per stick. Which axis means what is decided in the browser, not here -
   * and there are two answers, which is a trap worth stating in full because
   * nothing in the toolchain warns you about it.
   *
   * This WPILib alpha ships two Xbox-shaped controller classes that read the SAME
   * six HAL axes in DIFFERENT orders. Both were read off the enums rather than
   * remembered; each class's Axis constant carries an int `value` that goes
   * straight to DriverStationBackend.getStickAxis:
   *
   *   org.wpilib.driverstation.NiDsXboxController   0 LX  1 LY  2 LT  3 RT  4 RX  5 RY
   *   org.wpilib.driverstation.Gamepad              0 LX  1 LY  2 RX  3 RY  4 LT  5 RT
   *
   * and their buttons disagree too - NiDs has LeftBumper at 4 where Gamepad has
   * Back, and Gamepad carries a Guide button and four D-pad buttons that NiDs has
   * no numbers for at all.
   *
   * The two cannot both be fed from six axes, so the page picks, and it defaults
   * to the NiDs order. That is not a preference: it is what the Simulation GUI
   * writes when "Map gamepad" is ticked, which is what this bench has always
   * delivered, and a bench run whose right stick drove the triggers where a GUI
   * run drove the right stick would be the worst kind of difference between the
   * two modes - silent, and only visible on the hardware.
   */
  private static final int AXES = 6;

  /** Lines of robot output kept for the page. About a screenful of scrollback at
   *  the size the log pane renders; the terminal and the log file keep the rest. */
  private static final int LOG_LINES = 500;

  // ------------------------------------------------------------------ state --

  /** What the page has asked for. Distinct from "what the HAL currently says",
   *  which is the control loop's business and can differ for a whole tick after a
   *  watchdog expiry. Volatile because the HTTP threads write these and the
   *  control loop reads them. */
  private static volatile boolean wantEnabled = false;

  private static volatile boolean eStopped = false;

  /** The OpMode id from the page. 0 means none selected, which is what the robot
   *  framework reads as "run nonePeriodic". */
  private static volatile long opModeId = 0;

  /** Monotonic nanos of the last accepted heartbeat. System.nanoTime, never
   *  currentTimeMillis: WSL2 resyncs CLOCK_REALTIME against the host and steps it
   *  backwards by whole seconds mid-run (measured - see run-robot.sh), and a
   *  watchdog built on a clock that goes backwards does not fire. */
  private static volatile long lastBeatNanos = 0;

  /** Which client holds the enable. Set by /cmd?a=enable and by the first /ds
   *  from anybody while nothing is armed. Only this client's heartbeats hold the
   *  bus up; see the ownership note in the file header. */
  private static volatile String armOwner = null;

  /** The OpMode list the robot published, as the page last saw it. */
  private static volatile OpModeOption[] opModes = new OpModeOption[0];

  /** The most recent joystick frame from the page, applied whole by the control
   *  loop. An immutable object swapped into a volatile field rather than a mutable
   *  array under a lock: the reader can never see half of one browser tick's
   *  worth of stick, and there is no lock for a 50 Hz HTTP handler to contend on. */
  private static volatile PadFrame pads = PadFrame.EMPTY;

  /** Which joystick indices have been declared to the HAL this session. Declaring
   *  is sticky on purpose. A stick's axes and buttons only read back at all while
   *  their bit is set in the HAL's `available` mask - DriverStationBackend ANDs
   *  every read against it - so a pad that is unplugged and then un-declared would
   *  make the robot's `new Gamepad(0)` report itself disconnected and its buttons
   *  false, rather than centred. Centred is the honest reading for a pad that has
   *  gone: declare once, then neutralise rather than un-declare. */
  private static final boolean[] declared = new boolean[STICKS];

  private static final Ring log = new Ring(LOG_LINES);

  /** Whether run-robot.sh gave us a file to tail. Read once: note() is on the hot
   *  path of every state change and getenv is a syscall-shaped thing to do there. */
  private static final boolean HAVE_LOG_FILE =
      System.getenv("BENCH_WEBDS_LOG") != null && !System.getenv("BENCH_WEBDS_LOG").isEmpty();

  /** The OpMode options callback's registration, kept in a static field for the
   *  same reason TunerServer.java keeps its CANcoder in one: a CallbackStore is
   *  AutoCloseable and cancelling is exactly what closing it does, so a local that
   *  fell out of scope would be free to take the dropdown's only source of data
   *  with it. A static field is a GC root, so it cannot. */
  private static Object opModeCallback;

  /** Set once, at the top of main, so the status can report it. */
  private static String busName = "";
  private static String bindAddress = "";
  private static int httpPort = 0;
  private static long startNanos = 0;

  /** Rolling DS-tick measurements, written by the control loop only. */
  private static volatile double tickMeanMs = 0;
  private static volatile double tickMaxMs = 0;

  // ------------------------------------------------------------------- main --

  public static void main(String[] argv) throws Exception {
    if (argv.length < 3) {
      System.err.println("usage: BenchDS <http-port> <bus-name> <jar> [robot args...]");
      System.err.println("       Launch it through run-bench.ps1 (or CANable Bench), which resolves all three.");
      System.exit(2);
    }
    httpPort = parsePort(argv[0]);
    busName = argv[1];
    final String jarPath = argv[2];
    final String[] robotArgs = new String[Math.max(0, argv.length - 3)];
    System.arraycopy(argv, 3, robotArgs, 0, robotArgs.length);

    startNanos = System.nanoTime();

    // Same refusal as TunerServer.java, and for the same reason. The enable IS a
    // HAL DriverStation control word; with no HAL there is no word to write, and
    // the failure would be a driver station whose Enable button lights up green
    // and moves nothing. Stop instead of pretending.
    if (!HAL.initialize(500, 0)) {
      System.err.println("   [FAIL] HAL.initialize returned false, so the DriverStation");
      System.err.println("          control word cannot be written - and that word is what");
      System.err.println("          actually enables the actuators. Refusing to pretend.");
      System.exit(1);
    }

    // Attached, not e-stopped, not enabled - written before anything else so the
    // robot program never observes an undefined driver station, and so a bus that
    // opens during robot construction opens disabled.
    DriverStationSim.setDsAttached(true);
    DriverStationSim.setEStop(false);
    DriverStationSim.setEnabled(false);
    DriverStationSim.setOpMode(0);
    DriverStationSim.notifyNewData();

    // Registered BEFORE the robot runs. OpModeRobot.publishOpModes() fires this
    // once during startup and then only when the list changes; a callback added
    // afterwards would miss that one publish and leave the dropdown empty for the
    // whole session. initialNotify=true covers the case where something has
    // already published by the time we get here.
    opModeCallback = DriverStationSim.registerOpModeOptionsCallback((name, options) -> {
      opModes = options == null ? new OpModeOption[0] : options;
      note("driver station: " + opModes.length + " OpMode(s) published by the robot");
    }, true);

    final String logFile = System.getenv("BENCH_WEBDS_LOG");
    if (logFile != null && !logFile.isEmpty()) {
      startLogTail(Path.of(logFile));
    } else {
      // Not fatal, and worth saying out loud rather than showing an empty pane.
      // Only run-robot.sh sets this up (it points the whole process's stdout and
      // stderr through `tee`), so an empty value means somebody launched this by
      // hand and the log pane has nothing to read.
      note("no BENCH_WEBDS_LOG set - the log pane will stay empty; robot output is");
      note("on the terminal only. Launch through run-bench.ps1 (or CANable Bench) to get both.");
    }

    startHttp();

    // Disabling on the way out is what this hook is for, and - exactly as in
    // TunerServer.java - it is not what actually protects you. The 100 ms enable
    // lease is: Ctrl-C, a closed terminal, SIGKILL, a JVM segfault or the VM being
    // powered off all take the actuators down within a tenth of a second whether
    // or not a line of Java gets to run. This makes the terminal say so, and gives
    // the page one last event to render.
    Runtime.getRuntime().addShutdownHook(new Thread(() -> {
      wantEnabled = false;
      try {
        neutraliseAll();
        DriverStationSim.setEnabled(false);
        DriverStationSim.notifyNewData();
      } catch (Throwable ignored) {
        // A HAL that has already been torn down is not a reason to make a clean
        // exit look like a crash. The lease has stopped either way.
      }
      System.out.println("");
      System.out.println("   bus DISARMED - the enable stops here, output is off within "
          + FEED_TIMEOUT_MS + " ms");
      System.out.flush();
    }, "benchds-shutdown"));

    final Thread control = new Thread(BenchDS::controlLoop, "benchds-control");
    control.setDaemon(true);
    control.setPriority(Thread.NORM_PRIORITY + 2);
    control.start();

    banner();

    // The student's program, in this JVM, under this driver station. -cp put the
    // jar on the classpath without running it (that is what -jar would have done),
    // so the Main-Class has to be read out of the manifest and invoked by hand.
    final String mainClass = mainClassOf(jarPath);
    final Method robotMain;
    try {
      robotMain = Class.forName(mainClass, true, BenchDS.class.getClassLoader())
          .getMethod("main", String[].class);
    } catch (ClassNotFoundException e) {
      die("the jar's manifest names Main-Class " + mainClass + ", but that class is not\n"
          + "          on the classpath. Is " + jarPath + " a shadow jar?\n"
          + "          Build one:  .\\gradlew.bat shadowJar");
      return;
    } catch (NoSuchMethodException e) {
      die(mainClass + " has no `public static void main(String[])`.\n"
          + "          Nothing here can start that program.");
      return;
    }

    try {
      robotMain.invoke(null, (Object) robotArgs);
      // A robot program that returns has stopped being a robot program. Say so and
      // go, rather than sitting on a live driver station serving a page that
      // reports an enable nothing is listening to.
      note("robot program returned - the driver station is stopping with it");
    } catch (Throwable t) {
      final Throwable cause = t.getCause() == null ? t : t.getCause();
      note("ROBOT PROGRAM DIED: " + cause);
      for (StackTraceElement f : cause.getStackTrace()) {
        note("    at " + f);
      }
      cause.printStackTrace();
    } finally {
      wantEnabled = false;
      neutraliseAll();
      DriverStationSim.setEnabled(false);
      DriverStationSim.notifyNewData();
    }

    // A moment for the browser to receive the last log lines and the disabled
    // status before the socket goes. Nothing is armed by this point - wantEnabled
    // is already false and the lease has lapsed - so this delay costs nothing but
    // a readable last screen.
    Thread.sleep(1200);
    System.exit(0);
  }

  // --------------------------------------------------------- the control loop --

  /**
   * The whole of the driver station, in one place and at one rate.
   *
   * Every write to the HAL happens here rather than in the HTTP handlers, and that
   * is the design rather than tidiness. The control word, the OpMode and six
   * joysticks are read by the robot as ONE snapshot at each notifyNewData; writing
   * them from request threads would let a robot loop land between the axes and the
   * buttons of the same browser tick, or between the e-stop and the enable. Here
   * there is exactly one writer, one notify, and no interleaving to reason about.
   */
  private static void controlLoop() {
    long ticks = 0;
    double sumMs = 0;
    double maxMs = 0;
    long lastTick = System.nanoTime();
    boolean wasEnabled = false;
    boolean saidHeartbeatLoss = false;

    while (true) {
      final long now = System.nanoTime();
      final double dtMs = (now - lastTick) / 1e6;
      lastTick = now;
      sumMs += dtMs;
      if (dtMs > maxMs) maxMs = dtMs;
      if (++ticks >= 50) {
        tickMeanMs = sumMs / ticks;
        tickMaxMs = maxMs;
        ticks = 0;
        sumMs = 0;
        maxMs = 0;
      }

      final boolean beatAlive =
          lastBeatNanos != 0 && (now - lastBeatNanos) < HEARTBEAT_TIMEOUT_MS * 1_000_000L;

      // The watchdog. Latching the request off rather than merely computing a
      // false enable this tick, so that a page which comes back has to press
      // Enable again: silence for 400 ms is not something to recover from
      // silently, and a bus that re-arms itself the moment the Wi-Fi returns is
      // exactly the bench nobody in the room expected to move.
      if (wantEnabled && !beatAlive) {
        wantEnabled = false;
        if (!saidHeartbeatLoss) {
          saidHeartbeatLoss = true;
          note("HEARTBEAT LOST - disabled, and every joystick centred."
              + " Press Enable again when the page is back.");
        }
      }
      if (beatAlive) saidHeartbeatLoss = false;

      final boolean enable = wantEnabled && !eStopped;

      // Joysticks first, then the control word, then one notify for both. A frame
      // older than the heartbeat timeout is not stale data to be re-sent, it is a
      // pad nobody is holding: centre everything instead. A link that simply
      // stopped would leave the last axis values latched, and one of those axes
      // is a trigger bound to six volts.
      if (beatAlive) {
        applyPads(pads);
      } else {
        neutraliseAll();
      }

      // Re-asserted every pass rather than set once on change. The control word is
      // shared mutable state inside the HAL, notifyNewData is what wakes anything
      // caching it, and re-writing costs nothing measurable - it removes the whole
      // class of "something else set it back" from consideration. TunerServer.java
      // makes the same choice for the same reason.
      DriverStationSim.setEStop(eStopped);
      DriverStationSim.setDsAttached(true);

      final long mode = opModeId;
      DriverStationSim.setOpMode(mode);
      // Belt and braces. The id already carries the RobotMode in bits 56-57 and
      // the HAL folds the whole thing into the control word, so this is very
      // probably a second write of a value that is already right - but
      // nativeSetRobotMode is a separate entry point, and a control word whose
      // OpMode says Autonomous while its mode bits say UNKNOWN would put the robot
      // in nonePeriodic with the correct OpMode selected, which is precisely the
      // symptom nobody would think to look here for.
      DriverStationSim.setRobotMode(RobotMode.fromInt((int) ((mode >>> 56) & 3L)));

      DriverStationSim.setEnabled(enable);
      DriverStationSim.notifyNewData();

      // Fed only while enabled, matching what Phoenix's own AutoFeedEnable notifier
      // does. It is a local flag and not the thing a device obeys - the control
      // word above is - but an FRC-locked device wants both, and this costs one
      // call. See the measurements in TunerServer.java's header for why neither
      // half alone is enough.
      if (enable) {
        Unmanaged.feedEnable(FEED_TIMEOUT_MS);
      }

      if (enable != wasEnabled) {
        wasEnabled = enable;
        note(enable
            ? "ENABLED   opmode=" + opModeName(mode) + "  held by " + shortOwner()
            : "DISABLED");
      }

      try {
        Thread.sleep(DS_PERIOD_MS);
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        return;
      }
    }
  }

  // ---------------------------------------------------------------- joysticks --

  /**
   * Declare a joystick index to the HAL, once.
   *
   * Without this a pad is invisible: DriverStationBackend ANDs every axis, button
   * and POV read against an `available` mask that starts empty, so a robot reading
   * Gamepad(0).getLeftY() gets 0.0 back no matter what has been written into the
   * axis array. The Simulation GUI does the same declaration when you drag a
   * device onto a Joysticks[] slot; this is that drag.
   */
  private static void declare(int stick) {
    if (stick < 0 || stick >= STICKS || declared[stick]) return;
    declared[stick] = true;
    // "MaximumIndex" is a misnomer in the WPILib API - it sets the mask to
    // (1<<n)-1, so n is a count. Six axes, one POV, and fifteen buttons: fifteen
    // covers the widest of the two layouts (Gamepad, which numbers up to the
    // D-pad at 14). Declaring more than the NiDs layout uses costs nothing - the
    // extra bits are simply never set - and declaring too few would make the
    // D-pad silently unreadable in the layout that has one.
    DriverStationSim.setJoystickAxesMaximumIndex(stick, AXES);
    DriverStationSim.setJoystickPOVsMaximumIndex(stick, 1);
    DriverStationSim.setJoystickButtonsMaximumIndex(stick, 15);
    DriverStationSim.setJoystickIsGamepad(stick, true);
    // 2 is GenericHID.HIDType.XBOX_360. The browser's "standard gamepad" mapping
    // is the Xbox layout whatever the pad physically is, which is the layout this
    // file translates into, so that is what the robot is told it has.
    DriverStationSim.setJoystickGamepadType(stick, 2);
    DriverStationSim.setJoystickName(stick, "canable-bench web pad " + stick);
    note("joystick " + stick + " declared - the robot's Gamepad(" + stick + ") is live");
  }

  private static void applyPads(PadFrame frame) {
    for (Stick s : frame.sticks) {
      if (s.index < 0 || s.index >= STICKS) continue;
      declare(s.index);
      for (int a = 0; a < AXES; a++) {
        DriverStationSim.setJoystickAxis(s.index, a, s.axes[a]);
      }
      DriverStationDataJNI.setJoystickButtonsValue(s.index, s.buttons);
      DriverStationDataJNI.setJoystickPOV(s.index, 0, s.pov);
    }
    // Any declared stick the page did not send this tick has gone away - a pad
    // unplugged mid-session. Centre it rather than leave the last values it sent
    // standing, which on this bench is a held trigger and 6 V.
    for (int i = 0; i < STICKS; i++) {
      if (declared[i] && !frame.covers(i)) neutralise(i);
    }
  }

  /**
   * Centre one joystick: sticks to zero, triggers released, every button up, POV
   * centred.
   *
   * Unconditional over all six on the neutraliseAll() path, and per-stick with no
   * early return here, because this is the safety operation the whole daemon turns
   * on and a loop that stops at the first failure would leave the pads after it
   * holding whatever they last sent.
   */
  private static void neutralise(int stick) {
    for (int a = 0; a < AXES; a++) {
      try {
        DriverStationSim.setJoystickAxis(stick, a, 0.0);
      } catch (Throwable t) {
        System.out.println("   [FAIL] joystick " + stick + " axis " + a
            + " could NOT be centred: " + t);
      }
    }
    try {
      DriverStationDataJNI.setJoystickButtonsValue(stick, 0L);
      DriverStationDataJNI.setJoystickPOV(stick, 0, (byte) 0);
    } catch (Throwable t) {
      System.out.println("   [FAIL] joystick " + stick
          + " buttons/POV could NOT be centred: " + t);
    }
  }

  private static void neutraliseAll() {
    for (int i = 0; i < STICKS; i++) {
      if (declared[i]) neutralise(i);
    }
  }

  // --------------------------------------------------------------- HTTP layer --

  private static void startHttp() throws IOException {
    // Loopback by default, because there is no authentication on any of this - the
    // Enable button is a POST with no credential - so the port must not be
    // reachable from a network.
    //
    // BENCH_WEBDS_BIND exists because "loopback" does not mean the same thing on
    // this bench's own guest and something else. In the guest the answer is the
    // wildcard, and that is NOT a weakening: `hostfwd=tcp:127.0.0.1:5809-:5809`
    // forwards to the GUEST'S OWN address (slirp's 10.0.2.15), nothing outside the
    // guest can address its loopback at all, and the only network it has is a
    // private NAT living inside one QEMU process on one machine. A wildcard bind
    // there is reachable from strictly less than a loopback bind on the host.
    //
    // Loopback stays the DEFAULT because of the other place this can run: a team
    // that cannot get the installer past their school's policy can put the whole
    // bench on one Linux box and browse to it, and there the wildcard means an
    // unauthenticated Enable button on the network. See the fallback section in
    // SETUP.md - that is a decision to make deliberately, not to inherit.
    final String bind = System.getenv("BENCH_WEBDS_BIND");
    final InetSocketAddress addr =
        (bind == null || bind.isEmpty() || "127.0.0.1".equals(bind) || "loopback".equals(bind))
            ? new InetSocketAddress(InetAddress.getLoopbackAddress(), httpPort)
            : new InetSocketAddress(InetAddress.getByName(bind), httpPort);
    bindAddress = addr.getAddress().getHostAddress();
    final HttpServer http = HttpServer.create(addr, 32);

    // A real executor, not null. With no executor com.sun.net.httpserver runs every
    // handler on its single dispatcher thread - and /events never returns, so the
    // first page to connect would deadlock every heartbeat behind its own event
    // stream and the watchdog would disable a bench that was working perfectly.
    http.setExecutor(Executors.newCachedThreadPool(r -> {
      Thread t = new Thread(r, "benchds-http");
      t.setDaemon(true);
      return t;
    }));

    http.createContext("/", BenchDS::handlePage);
    http.createContext("/ds", BenchDS::handleDs);
    http.createContext("/cmd", BenchDS::handleCmd);
    http.createContext("/events", BenchDS::handleEvents);
    http.start();
  }

  private static void handlePage(HttpExchange ex) throws IOException {
    if (!"/".equals(ex.getRequestURI().getPath())) {
      send(ex, 404, "text/plain", "no");
      return;
    }
    send(ex, 200, "text/html; charset=utf-8", PAGE);
  }

  /**
   * The heartbeat, and the joysticks, in one request.
   *
   * Deliberately the same request. The thing that must hold the enable up is
   * evidence that a live page is still driving, and a pad frame IS that evidence -
   * splitting them would allow the state where beats arrive and stick values do
   * not, which is a bench that stays armed while its controller has silently
   * stopped updating.
   *
   * Body format, one line per pad, chosen so it can be parsed with split() and no
   * JSON reader (there is none in the JDK, and this file takes no dependencies):
   *
   *     p &lt;stick&gt; &lt;lx&gt; &lt;ly&gt; &lt;rx&gt; &lt;ry&gt; &lt;lt&gt; &lt;rt&gt; &lt;buttonMask&gt; &lt;pov&gt;
   */
  private static void handleDs(HttpExchange ex) throws IOException {
    final String client = param(ex, "c");
    final String body = readBody(ex);

    // No id, no heartbeat. Ownership below is the only thing keeping a forgotten
    // second tab from holding this bus up, and a null client would compare equal
    // to a null owner and walk straight through it.
    if (client == null || client.isEmpty()) {
      send(ex, 400, "text/plain", "no client id");
      return;
    }

    // Ownership. While something is armed, only the owner's beats count: a second
    // tab left open on another desk must not be able to hold this bus up, and its
    // pad frames must not reach the robot. While nothing is armed there is nothing
    // to protect, so the most recent poster becomes the presumptive owner and the
    // page it belongs to is the one that will hold the enable when it presses it.
    final boolean armed = wantEnabled;
    if (armed && !client.equals(armOwner)) {
      send(ex, 409, "text/plain", "another page holds the enable");
      return;
    }
    if (!armed) armOwner = client;

    final List<Stick> sticks = new ArrayList<>(2);
    for (String line : body.split("\n")) {
      final String[] f = line.trim().split("\\s+");
      if (f.length != 10 || !"p".equals(f[0])) continue;
      try {
        final Stick s = new Stick(Integer.parseInt(f[1]));
        for (int a = 0; a < AXES; a++) {
          // Clamped here rather than trusted. The browser is not an adversary, but
          // a non-standard pad reporting an axis outside -1..1 would be scaled by
          // robot code that has every right to assume the contract, and a stick
          // that reads 1.8 is a command nobody wrote.
          s.axes[a] = clamp(Float.parseFloat(f[2 + a]));
        }
        s.buttons = Long.parseLong(f[8]);
        s.pov = (byte) Integer.parseInt(f[9]);
        sticks.add(s);
      } catch (NumberFormatException e) {
        // One malformed line is dropped; the frame is still applied. The heartbeat
        // is what matters for safety, and a frame missing one pad is centred by
        // applyPads' own sweep rather than left holding its last value.
      }
    }

    pads = new PadFrame(sticks.toArray(new Stick[0]));
    lastBeatNanos = System.nanoTime();
    send(ex, 204, null, null);
  }

  private static void handleCmd(HttpExchange ex) throws IOException {
    final String action = param(ex, "a");
    final String client = param(ex, "c");
    switch (action == null ? "" : action) {
      case "enable" -> {
        if (eStopped) {
          send(ex, 409, "text/plain", "e-stopped");
          return;
        }
        if (client == null || client.isEmpty()) {
          send(ex, 400, "text/plain", "no client id");
          return;
        }
        // Taking the enable also takes ownership and starts the heartbeat, so the
        // watchdog cannot fire on a stale timestamp in the first tick.
        armOwner = client;
        lastBeatNanos = System.nanoTime();
        wantEnabled = true;
      }
      // Never ownership-checked. Any page, any tab, any time: the one thing a
      // second browser window must always be able to do is stop the robot.
      case "disable" -> wantEnabled = false;
      case "estop" -> {
        eStopped = true;
        wantEnabled = false;
        note("E-STOP pressed. It latches - clear it deliberately when the bench is safe.");
      }
      // Purely so it lands in the log and on the terminal. Which controller class
      // the page is feeding decides what every axis on the wire means, and a
      // session where the pad "did the wrong thing" is diagnosed from this line.
      // Nothing on this side acts on it: the remap happens in the browser, which
      // is the only place that knows what the pad reported.
      case "layout" -> {
        final String id = param(ex, "id");
        note("pad layout: " + ("gamepad".equals(id) ? "Gamepad (2027)"
            : "ds".equals(id) ? "Driver Station (NiDsXboxController)" : String.valueOf(id)));
      }
      case "clearestop" -> {
        eStopped = false;
        note("e-stop cleared; still disabled until Enable is pressed");
      }
      case "opmode" -> {
        final String id = param(ex, "id");
        long parsed = 0;
        try {
          parsed = id == null ? 0 : Long.parseLong(id);
        } catch (NumberFormatException e) {
          send(ex, 400, "text/plain", "bad opmode id");
          return;
        }
        // Changing OpMode under a running robot is a live mode change, so it is
        // done from the disabled state only. The Simulation GUI allows the switch
        // while enabled and the robot ends one OpMode and begins another with the
        // actuators still live; on a bench with an arm on it that is a surprise
        // worth one extra click.
        if (wantEnabled) {
          send(ex, 409, "text/plain", "disable before changing OpMode");
          return;
        }
        opModeId = parsed;
        note("opmode selected: " + opModeName(parsed));
      }
      default -> {
        send(ex, 400, "text/plain", "unknown command");
        return;
      }
    }
    send(ex, 204, null, null);
  }

  private static void handleEvents(HttpExchange ex) throws IOException {
    ex.getResponseHeaders().add("Content-Type", "text/event-stream; charset=utf-8");
    ex.getResponseHeaders().add("Cache-Control", "no-store");
    ex.sendResponseHeaders(200, 0);
    final OutputStream out = ex.getResponseBody();
    try {
      long cursor = log.firstSeq();
      while (true) {
        final StringBuilder sb = new StringBuilder(1024);
        sb.append("data: ").append(status());
        final Ring.Chunk chunk = log.since(cursor);
        cursor = chunk.next;
        sb.append("\nevent: state\n\n");
        for (String line : chunk.lines) {
          sb.append("data: ").append(line.replace("\r", "")).append("\nevent: log\n\n");
        }
        out.write(sb.toString().getBytes(StandardCharsets.UTF_8));
        out.flush();
        Thread.sleep(200);
      }
    } catch (IOException e) {
      // The page went away. Nothing to do about it here: this connection closing is
      // not what disables the robot - the heartbeat watchdog is - so this is a
      // tidy-up and not a safety path.
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
    } finally {
      try {
        ex.close();
      } catch (Throwable ignored) {
        // Already gone.
      }
    }
  }

  // ------------------------------------------------------------------ status --

  private static String status() {
    final long now = System.nanoTime();
    final boolean beatAlive =
        lastBeatNanos != 0 && (now - lastBeatNanos) < HEARTBEAT_TIMEOUT_MS * 1_000_000L;
    final StringBuilder sb = new StringBuilder(512);
    sb.append('{');
    sb.append("\"enabled\":").append(DriverStationSim.getEnabled());
    sb.append(",\"estop\":").append(eStopped);
    sb.append(",\"want\":").append(wantEnabled);
    sb.append(",\"beat\":").append(beatAlive);
    sb.append(",\"owner\":\"").append(esc(shortOwner())).append('"');
    sb.append(",\"bus\":\"").append(esc(busName)).append('"');
    sb.append(",\"busUp\":").append(busUp());
    sb.append(",\"rx\":").append(netStat("rx_packets"));
    sb.append(",\"tx\":").append(netStat("tx_packets"));
    sb.append(",\"opmode\":").append(opModeId);
    sb.append(",\"opmodeName\":\"").append(esc(opModeName(opModeId))).append('"');
    sb.append(",\"mode\":\"").append(esc(DriverStationSim.getRobotMode().toString())).append('"');
    sb.append(",\"tickMean\":").append(round2(tickMeanMs));
    sb.append(",\"tickMax\":").append(round2(tickMaxMs));
    sb.append(",\"up\":").append((now - startNanos) / 1_000_000_000L);
    sb.append(",\"sticks\":[");
    for (int i = 0, n = 0; i < STICKS; i++) {
      if (!declared[i]) continue;
      if (n++ > 0) sb.append(',');
      sb.append(i);
    }
    sb.append(']');
    sb.append(",\"opmodes\":[");
    final OpModeOption[] opts = opModes;
    for (int i = 0; i < opts.length; i++) {
      if (i > 0) sb.append(',');
      sb.append("{\"id\":").append(opts[i].id)
          .append(",\"name\":\"").append(esc(opts[i].name)).append('"')
          .append(",\"group\":\"").append(esc(opts[i].group == null ? "" : opts[i].group)).append('"')
          .append(",\"mode\":\"").append(esc(opts[i].getMode().toString())).append("\"}");
    }
    sb.append("]}");
    return sb.toString();
  }

  private static boolean busUp() {
    if (busName.isEmpty()) return false;
    return Files.isDirectory(Path.of("/sys/class/net/" + busName));
  }

  /**
   * Frame counters straight off the interface, because that is the only reading
   * here that comes from the wire rather than from something this program believes.
   * `ip -s link show` prints the same two numbers.
   */
  private static long netStat(String which) {
    if (busName.isEmpty()) return -1;
    try {
      return Long.parseLong(
          Files.readString(Path.of("/sys/class/net/" + busName + "/statistics/" + which)).trim());
    } catch (Exception e) {
      return -1;
    }
  }

  private static String opModeName(long id) {
    if (id == 0) return "none";
    for (OpModeOption o : opModes) {
      if (o.id == id) return o.name;
    }
    return "id " + id;
  }

  private static String shortOwner() {
    final String o = armOwner;
    return o == null ? "-" : o.substring(0, Math.min(6, o.length()));
  }

  // -------------------------------------------------------------- log capture --

  /**
   * Tail the file run-robot.sh is teeing this whole process into.
   *
   * Reading a file rather than wrapping System.out is not laziness - it is the only
   * way to see the line that matters. "CANbus Connected: canivore" is printed by
   * Phoenix's native library straight to file descriptor 1; it never passes through
   * java.lang.System.out, so a PrintStream wrapper would show every line of Java
   * output and miss the one piece of proof that a real bus is open. run-robot.sh
   * redirects the process's own descriptors through `tee` instead, which catches
   * both halves, and passes the path here.
   */
  private static void startLogTail(Path file) {
    final Thread t = new Thread(() -> {
      long pos = 0;
      final StringBuilder partial = new StringBuilder(240);
      while (true) {
        try (RandomAccessFile raf = new RandomAccessFile(file.toFile(), "r")) {
          final long len = raf.length();
          // Truncated or replaced under us - a new session writing the same path.
          // Start again rather than seek past the end and read nothing forever.
          if (len < pos) {
            pos = 0;
            partial.setLength(0);
          }
          if (len > pos) {
            raf.seek(pos);
            final byte[] buf = new byte[(int) Math.min(len - pos, 64 * 1024)];
            final int n = raf.read(buf);
            if (n > 0) {
              pos += n;
              for (int i = 0; i < n; i++) {
                final char ch = (char) (buf[i] & 0xFF);
                if (ch == '\n') {
                  log.add(partial.toString());
                  partial.setLength(0);
                } else if (ch != '\r') {
                  partial.append(ch);
                  // A native library that never emits a newline must not be able to
                  // grow this without bound.
                  if (partial.length() > 4000) {
                    log.add(partial.toString());
                    partial.setLength(0);
                  }
                }
              }
            }
          }
        } catch (IOException e) {
          // The file does not exist yet: tee creates it a moment after we start.
          // Retrying silently is right; saying so once a second would be the noise.
        }
        try {
          Thread.sleep(150);
        } catch (InterruptedException e) {
          Thread.currentThread().interrupt();
          return;
        }
      }
    }, "benchds-logtail");
    t.setDaemon(true);
    t.start();
  }

  /**
   * Say something on the terminal AND in the page's log.
   *
   * Printed rather than added to the ring directly: the tail is reading the file
   * this print lands in, so going through stdout keeps the driver station's own
   * messages in the same stream, in the same order, as the robot's. Add them to the
   * ring here as well and every one would appear twice.
   */
  private static void note(String message) {
    System.out.println("   " + message);
    System.out.flush();
    // With no log file there is no tail, so nothing else would ever put this in
    // front of the person reading the page.
    if (!HAVE_LOG_FILE) log.add("   " + message);
  }

  // ------------------------------------------------------------------ helpers --

  private static int parsePort(String s) {
    int p;
    try {
      p = Integer.parseInt(s);
    } catch (NumberFormatException e) {
      die("http port '" + s + "' is not a number.");
      return 0;
    }
    if (p < 1 || p > 65535) {
      die("http port " + p + " is outside 1-65535.");
    }
    return p;
  }

  private static String mainClassOf(String jarPath) {
    try (JarFile jar = new JarFile(jarPath)) {
      final Manifest m = jar.getManifest();
      final String cls = m == null ? null : m.getMainAttributes().getValue("Main-Class");
      if (cls == null || cls.isEmpty()) {
        die("no Main-Class in " + jarPath + "'s manifest.\n"
            + "          -cp needs to be told what to run, and this jar does not say.\n"
            + "          Build a shadow jar:  .\\gradlew.bat shadowJar");
      }
      return cls;
    } catch (IOException e) {
      die("cannot read " + jarPath + ": " + e);
      return null;
    }
  }

  private static float clamp(float v) {
    if (Float.isNaN(v)) return 0f;
    return v < -1f ? -1f : (v > 1f ? 1f : v);
  }

  private static double round2(double v) {
    return Math.round(v * 100.0) / 100.0;
  }

  private static String param(HttpExchange ex, String key) {
    final String q = ex.getRequestURI().getRawQuery();
    if (q == null) return null;
    for (String kv : q.split("&")) {
      final int eq = kv.indexOf('=');
      if (eq > 0 && kv.substring(0, eq).equals(key)) {
        return java.net.URLDecoder.decode(kv.substring(eq + 1), StandardCharsets.UTF_8);
      }
    }
    return null;
  }

  private static String readBody(HttpExchange ex) throws IOException {
    try (InputStream in = ex.getRequestBody()) {
      // Bounded. A 50 Hz endpoint reading an unbounded body is a way to run this
      // JVM out of heap from a browser tab; six pads is under 400 bytes.
      final byte[] buf = in.readNBytes(8192);
      return new String(buf, StandardCharsets.UTF_8);
    }
  }

  private static void send(HttpExchange ex, int code, String type, String body) throws IOException {
    final byte[] bytes = body == null ? new byte[0] : body.getBytes(StandardCharsets.UTF_8);
    if (type != null) ex.getResponseHeaders().add("Content-Type", type);
    ex.getResponseHeaders().add("Cache-Control", "no-store");
    ex.sendResponseHeaders(code, bytes.length == 0 ? -1 : bytes.length);
    if (bytes.length > 0) {
      try (OutputStream out = ex.getResponseBody()) {
        out.write(bytes);
      }
    } else {
      ex.close();
    }
  }

  private static String esc(String s) {
    if (s == null) return "";
    final StringBuilder sb = new StringBuilder(s.length() + 8);
    for (int i = 0; i < s.length(); i++) {
      final char c = s.charAt(i);
      switch (c) {
        case '"' -> sb.append("\\\"");
        case '\\' -> sb.append("\\\\");
        case '\n' -> sb.append("\\n");
        case '\t' -> sb.append("\\t");
        default -> {
          if (c < 0x20) sb.append(String.format(Locale.ROOT, "\\u%04x", (int) c));
          else sb.append(c);
        }
      }
    }
    return sb.toString();
  }

  private static void die(String message) {
    System.err.println("");
    System.err.println("   [FAIL] " + message);
    System.exit(1);
  }

  private static void banner() {
    System.out.println("");
    System.out.println("   ============================================================");
    System.out.println("   bench driver station - open this in a browser:");
    System.out.println("");
    System.out.println("       http://127.0.0.1:" + httpPort + "/");
    if (bindAddress != null && !bindAddress.isEmpty()) {
      System.out.println("       (listening on " + bindAddress + ")");
    }
    System.out.println("");
    System.out.println("     bus         " + busName);
    System.out.println("     Tuner X     127.0.0.1        (Phoenix diagnostics, TCP 1250)");
    System.out.println("     enable      held by the page - close it and the robot stops");
    System.out.println("");
    System.out.println("   The page's Enable is the Simulation GUI's Enable: it writes the");
    System.out.println("   same HAL control word. What your OpMode commands will move.");
    System.out.println("   Stop (Ctrl-C in a terminal) disables, whatever the browser thinks.");
    System.out.println("   ============================================================");
    System.out.println("");
    System.out.flush();
  }

  // -------------------------------------------------------------- small types --

  /** One joystick's worth of one browser tick. */
  private static final class Stick {
    final int index;
    final float[] axes = new float[AXES];
    long buttons;
    byte pov;

    Stick(int index) {
      this.index = index;
    }
  }

  /** Every pad the page reported in one tick, immutable once published. */
  private static final class PadFrame {
    static final PadFrame EMPTY = new PadFrame(new Stick[0]);
    final Stick[] sticks;

    PadFrame(Stick[] sticks) {
      this.sticks = sticks;
    }

    boolean covers(int index) {
      for (Stick s : sticks) {
        if (s.index == index) return true;
      }
      return false;
    }
  }

  /** A fixed-size line buffer with a monotonic sequence number, so each browser
   *  can ask for "everything after what I already have" without the server keeping
   *  per-connection state. */
  private static final class Ring {
    private final String[] lines;
    private long next = 0;

    Ring(int capacity) {
      lines = new String[capacity];
    }

    synchronized void add(String line) {
      lines[(int) (next % lines.length)] = line;
      next++;
    }

    synchronized long firstSeq() {
      return Math.max(0, next - lines.length);
    }

    synchronized Chunk since(long seq) {
      final long from = Math.max(seq, Math.max(0, next - lines.length));
      final List<String> out = new ArrayList<>((int) Math.min(next - from, lines.length));
      for (long i = from; i < next; i++) {
        final String s = lines[(int) (i % lines.length)];
        if (s != null) out.add(s);
      }
      return new Chunk(out, next);
    }

    record Chunk(List<String> lines, long next) {}
  }

  // ------------------------------------------------------------------ the page --

  private static final String PAGE = """
<!doctype html>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>bench driver station</title>
<style>
  :root { color-scheme: dark; --bg:#14161a; --panel:#1c2027; --line:#2c323c;
          --ink:#e6e9ef; --dim:#8b93a1; --ok:#3ecf6a; --warn:#e8b339; --bad:#e8544a; }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--ink);
         font:14px/1.45 ui-monospace,"Cascadia Mono",Consolas,monospace; }
  header { padding:10px 16px; border-bottom:1px solid var(--line);
           display:flex; align-items:center; gap:16px; flex-wrap:wrap; }
  h1 { font-size:15px; margin:0; letter-spacing:.06em; text-transform:uppercase; }
  #state { font-weight:700; padding:3px 12px; border-radius:3px; letter-spacing:.08em; }
  .s-dis { background:#2c323c; color:var(--dim); }
  .s-en  { background:var(--ok); color:#08240f; }
  .s-es  { background:var(--bad); color:#2a0503; }
  .s-off { background:#3a2020; color:var(--bad); }
  main { display:grid; grid-template-columns:minmax(320px,1fr) minmax(340px,1.4fr);
         gap:14px; padding:14px; align-items:start; }
  @media (max-width:820px) { main { grid-template-columns:1fr; } }
  section { background:var(--panel); border:1px solid var(--line); border-radius:6px; padding:12px; }
  h2 { font-size:11px; margin:0 0 10px; color:var(--dim);
       letter-spacing:.12em; text-transform:uppercase; }
  button { font:inherit; font-weight:700; letter-spacing:.06em; border:1px solid var(--line);
           border-radius:4px; padding:12px 10px; background:#252b34; color:var(--ink); cursor:pointer; }
  button:hover:not(:disabled) { border-color:#4a5568; }
  button:disabled { opacity:.35; cursor:not-allowed; }
  #enable { background:#1d3a26; border-color:#2f6b41; }
  #enable:hover:not(:disabled) { background:#245231; }
  #disable { background:#2b3038; }
  #estop { background:#4a1712; border-color:#7d2a22; grid-column:1/-1; padding:16px; font-size:16px; }
  #estop:hover { background:#651e17; }
  .btns { display:grid; grid-template-columns:1fr 1fr; gap:8px; }
  select { font:inherit; width:100%; padding:8px; background:#252b34; color:var(--ink);
           border:1px solid var(--line); border-radius:4px; }
  table { width:100%; border-collapse:collapse; }
  td { padding:2px 0; vertical-align:top; }
  td:first-child { color:var(--dim); width:9.5em; }
  #log { background:#0e1013; border:1px solid var(--line); border-radius:4px; margin:0;
         padding:8px; height:44vh; min-height:220px; overflow:auto; white-space:pre-wrap;
         word-break:break-word; font-size:12px; line-height:1.35; }
  .pad { border-top:1px solid var(--line); padding-top:8px; margin-top:8px; }
  .pad:first-of-type { border-top:0; padding-top:0; margin-top:0; }
  .bar { height:6px; background:#0e1013; border-radius:3px; overflow:hidden; margin:2px 0 6px; }
  .bar i { display:block; height:100%; background:var(--dim); }
  .note { color:var(--dim); font-size:12px; margin-top:8px; }
  .warn { color:var(--warn); }
  .bad { color:var(--bad); }
  .ok { color:var(--ok); }
  kbd { background:#252b34; border:1px solid var(--line); border-radius:3px; padding:0 4px; }
</style>

<header>
  <h1>bench driver station</h1>
  <span id="state" class="s-off">CONNECTING</span>
  <span id="link" class="note"></span>
</header>

<main>
  <div>
    <section>
      <h2>control</h2>
      <div class="btns">
        <button id="enable">ENABLE</button>
        <button id="disable">DISABLE</button>
        <button id="estop">E-STOP</button>
      </div>
      <div class="note">
        <kbd>Enter</kbd> enables, <kbd>Space</kbd> and <kbd>Esc</kbd> disable.
        The enable is held by this page: close it, hide it or lose the connection
        and the robot is disabled within 400&nbsp;ms.
      </div>
    </section>

    <section style="margin-top:14px">
      <h2>opmode</h2>
      <select id="opmode"><option value="0">- none -</option></select>
      <div class="note" id="opnote">Pick one before enabling, or the robot runs
        <code>nonePeriodic()</code> and nothing of yours happens.</div>
    </section>

    <section style="margin-top:14px">
      <h2>status</h2>
      <table>
        <tr><td>bus</td><td id="st-bus">-</td></tr>
        <tr><td>frames rx / tx</td><td id="st-frames">-</td></tr>
        <tr><td>robot mode</td><td id="st-mode">-</td></tr>
        <tr><td>DS tick</td><td id="st-tick">-</td></tr>
        <tr><td>heartbeat</td><td id="st-beat">-</td></tr>
        <tr><td>uptime</td><td id="st-up">-</td></tr>
      </table>
    </section>

    <section style="margin-top:14px">
      <h2>gamepads</h2>
      <div id="pads" class="note">Press a button on a controller to wake it up.</div>
    </section>
  </div>

  <section>
    <h2>robot output</h2>
    <pre id="log"></pre>
  </section>
</main>

<script>
"use strict";
// One page, one client id. It is what the server uses to decide whose heartbeat
// holds the enable, so a second tab cannot keep a bus armed after this one has
// gone. Not a credential - there is no authentication here at all, and the port
// is bound to loopback for exactly that reason.
const CLIENT = Math.random().toString(36).slice(2) + Math.random().toString(36).slice(2);

const $ = (id) => document.getElementById(id);
let live = { enabled:false, estop:false, want:false, sticks:[], opmodes:[] };
let inflight = false;
let lastOpModeSig = "";

// ---------------------------------------------------------------- commands --
async function cmd(action, extra) {
  const q = "/cmd?a=" + action + "&c=" + CLIENT + (extra || "");
  try { await fetch(q, { method:"POST" }); } catch (e) { /* watchdog handles it */ }
}
$("enable").onclick  = () => cmd("enable");
$("disable").onclick = () => cmd("disable");
$("estop").onclick   = () => { if (live.estop) cmd("clearestop"); else cmd("estop"); };
$("opmode").onchange = (e) => cmd("opmode", "&id=" + e.target.value);

document.addEventListener("keydown", (e) => {
  if (e.target.tagName === "SELECT") return;
  if (e.key === "Enter") { e.preventDefault(); cmd("enable"); }
  if (e.key === " " || e.key === "Escape") { e.preventDefault(); cmd("disable"); }
});

// Leaving, or merely stopping being visible, disables. sendBeacon because a
// normal fetch is cancelled when the page goes away, and this is the one request
// that must survive the page going away. The server-side watchdog would catch it
// 400 ms later regardless; this makes it immediate.
function bail() {
  try { navigator.sendBeacon("/cmd?a=disable&c=" + CLIENT, ""); } catch (e) {}
}
addEventListener("pagehide", bail);
addEventListener("beforeunload", bail);
document.addEventListener("visibilitychange", () => {
  // A driver station you cannot see is one you are not driving. The real FRC
  // Driver Station applies the same rule to its own window losing focus, and the
  // browser would enforce a version of it anyway - background tabs have their
  // timers throttled to about 1 Hz, which the 400 ms watchdog would read as a
  // dead page. Better to mean it than to have it happen.
  if (document.visibilityState !== "visible") { cmd("disable"); }
});

// -------------------------------------------------------------- the gamepads --
// Browser "standard mapping" is the Xbox layout whatever the pad physically is:
//   axes    0 LX  1 LY  2 RX  3 RY            (Y positive = down, as WPILib wants)
//   buttons 0 A  1 B  2 X  3 Y  4 LB  5 RB  6 LT  7 RT  8 Back  9 Start
//          10 LS 11 RS 12 up 13 down 14 left 15 right 16 Guide
//
// WPILib does not have one answer for where those go. This alpha ships two
// Xbox-shaped classes over the same six HAL axes, in different orders, and your
// robot code has already picked one by which class it imported:
//
//   ds       NiDsXboxController / CommandNiDsXboxController - what the real NI
//            Driver Station sends, and what the Simulation GUI writes with
//            "Map gamepad" ticked. The default here, so a bench run and a GUI
//            run feel identical.
//   gamepad  Gamepad / CommandGamepad - the new 2027 class. Sticks before
//            triggers, a Guide button, and the D-pad as four real buttons.
//
// Pick the wrong one and nothing errors: the right stick drives the triggers.
// The dropdown at the bottom of the gamepad panel is the fix, and it takes effect
// on the next 20 ms tick with no restart.
const LAYOUTS = {
  ds: {
    label: "Driver Station (NiDsXboxController)",
    // HAL axis index for browser axes LX, LY, RX, RY - then the two triggers.
    lx: 0, ly: 1, rx: 4, ry: 5, lt: 2, rt: 3,
    // [browser button index, HAL button bit]
    buttons: [[0,0],[1,1],[2,2],[3,3],[4,4],[5,5],[8,6],[9,7],[10,8],[11,9]],
  },
  gamepad: {
    label: "Gamepad (2027)",
    lx: 0, ly: 1, rx: 2, ry: 3, lt: 4, rt: 5,
    buttons: [[0,0],[1,1],[2,2],[3,3],[8,4],[16,5],[9,6],[10,7],[11,8],[4,9],
              [5,10],[12,11],[13,12],[14,13],[15,14]],
  },
};
let layout = "ds";
try { if (LAYOUTS[localStorage.getItem("benchds.layout")]) layout = localStorage.getItem("benchds.layout"); } catch (e) {}

// POVDirection in 2027 is a BITMASK, not an angle: UP 1, RIGHT 2, DOWN 4, LEFT 8,
// and the diagonals are the OR of their two edges. Nothing like the 0-315 degree
// POV of previous seasons. It is the same in both layouts - GenericHID.getPOV is
// on the base class - so the D-pad reaches robot code either way, and only the
// four D-pad BUTTONS are exclusive to the Gamepad layout.
const POV_UP = 1, POV_RIGHT = 2, POV_DOWN = 4, POV_LEFT = 8;

// Which Joystick[] each pad drives. Defaults to the browser's own slot, which is
// stable for the life of a connection and is not reused while a pad still holds
// it - so unplugging the pad on Joystick[0] leaves Joystick[1] where it was.
// It is NOT the XInput slot: no browser exposes that, so where the two disagree
// this dropdown is how you say which you meant.
const slotOf = {};

function padFrames() {
  const pads = navigator.getGamepads ? navigator.getGamepads() : [];
  const frames = [];
  for (const g of pads) {
    if (!g || !g.connected) continue;
    const stick = (slotOf[g.index] !== undefined) ? slotOf[g.index] : Math.min(g.index, 5);
    const ax = g.axes, bt = g.buttons, L = LAYOUTS[layout];
    const val = (i) => (bt[i] ? bt[i].value : 0);
    const on  = (i) => (bt[i] ? (bt[i].pressed || bt[i].value > 0.5) : false);
    let mask = 0n;
    for (const [from, to] of L.buttons) { if (on(from)) mask |= (1n << BigInt(to)); }
    let pov = 0;
    if (on(12)) pov |= POV_UP;
    if (on(13)) pov |= POV_DOWN;
    if (on(14)) pov |= POV_LEFT;
    if (on(15)) pov |= POV_RIGHT;
    const a = [0, 0, 0, 0, 0, 0];
    a[L.lx] = ax[0] || 0;
    a[L.ly] = ax[1] || 0;
    a[L.rx] = ax[2] || 0;
    a[L.ry] = ax[3] || 0;
    a[L.lt] = val(6);
    a[L.rt] = val(7);
    frames.push({ g, stick, a, mask, pov });
  }
  return frames;
}

function anyActive(frames) {
  for (const f of frames) {
    if (f.mask !== 0n || f.pov !== 0) return true;
    for (let i = 0; i < 6; i++) { if (Math.abs(f.a[i]) > 0.08) return true; }
  }
  return false;
}

// 50 Hz while it matters, 10 Hz while it does not. The full rate is what the
// robot's own 50 Hz loop expects, and paying it constantly is real work on an
// emulated CPU for a bench sitting disabled with nobody touching a stick.
let sinceSend = 0;
let lastFrames = [];
function tick() {
  const frames = padFrames();
  lastFrames = frames;
  const fast = live.want || live.enabled || anyActive(frames);
  sinceSend += 20;
  if (!fast && sinceSend < 100) return;
  sinceSend = 0;
  if (inflight) return;   // never queue up behind a slow reply
  let body = "";
  for (const f of frames) {
    body += "p " + f.stick + " " + f.a.map((v) => v.toFixed(4)).join(" ")
          + " " + f.mask.toString() + " " + f.pov + "\\n";
  }
  inflight = true;
  fetch("/ds?c=" + CLIENT, { method:"POST", body })
    .catch(() => {})
    .finally(() => { inflight = false; });
}
setInterval(tick, 20);
// Drawing is on its own, slower timer, and deliberately not inside tick(). The
// pad panel contains two dropdowns; rebuilding it fifty times a second would
// close them the instant they were opened, so nobody could ever change either
// one. Ten frames a second is more than enough to watch a stick move, and the
// structure below is rebuilt only when the set of pads or the layout changes.
setInterval(() => renderPads(lastFrames), 100);

function layoutPicker() {
  return '<div class="note" style="margin-top:10px">robot reads pads as '
    + '<select id="layout">'
    + Object.keys(LAYOUTS).map((k) => '<option value="' + k + '"'
        + (k === layout ? " selected" : "") + ">" + LAYOUTS[k].label + "</option>").join("")
    + "</select></div>";
}

// The structure of the pad panel is rebuilt only when it actually changes shape -
// a controller appearing or going away, or the layout being switched. Everything
// that moves fifty times a second is a text node or a width, written through
// cached references, so the two dropdowns in here survive being looked at.
let padShape = "";
let padCells = [];
function renderPads(frames) {
  const host = $("pads");
  const L = LAYOUTS[layout];
  const shape = layout + "|" + frames.map((f) => f.g.index + ":" + f.stick + ":" + f.g.id).join("|");
  if (shape !== padShape) {
    padShape = shape;
    padCells = [];
    // Axis names in HAL order, which is what the robot reads them as - so the
    // labels move when the layout changes, and a wrong layout shows up here as
    // "LT" jumping when you push the right stick, rather than only on hardware.
    const names = [];
    names[L.lx] = "LX"; names[L.ly] = "LY"; names[L.rx] = "RX";
    names[L.ry] = "RY"; names[L.lt] = "LT"; names[L.rt] = "RT";
    let html = frames.length ? "" : '<div class="note">No controller seen yet. Press a'
      + " button on one - browsers hide a gamepad until it is used.</div>";
    frames.forEach((f, n) => {
      const nonStd = f.g.mapping !== "standard";
      html += '<div class="pad"><div>Joystick[<select data-idx="' + f.g.index + '">'
           + [0,1,2,3,4,5].map((k) => '<option value="' + k + '"'
               + (k === f.stick ? " selected" : "") + ">" + k + "</option>").join("")
           + "</select>] &larr; " + escapeHtml(f.g.id.slice(0, 42))
           + (nonStd ? ' <span class="warn">(non-standard mapping - axes may be wrong)</span>' : "")
           + "</div>";
      for (let i = 0; i < 6; i++) {
        html += '<div class="note" id="ax' + n + "_" + i + '">axis ' + i + " " + names[i]
             + '</div><div class="bar"><i id="bar' + n + "_" + i + '"></i></div>';
      }
      html += '<div class="note" id="btn' + n + '"></div></div>';
    });
    host.className = "";
    host.innerHTML = html + layoutPicker();
    wireControls(host);
    frames.forEach((f, n) => {
      const row = { axes: [], bars: [], names: names, btn: $("btn" + n) };
      for (let i = 0; i < 6; i++) {
        row.axes.push($("ax" + n + "_" + i));
        row.bars.push($("bar" + n + "_" + i));
      }
      padCells.push(row);
    });
  }
  frames.forEach((f, n) => {
    const row = padCells[n];
    if (!row) return;
    for (let i = 0; i < 6; i++) {
      const v = f.a[i];
      row.axes[i].textContent = "axis " + i + " " + row.names[i] + " " + v.toFixed(2);
      const pct = (i === L.lt || i === L.rt) ? v * 100 : (v + 1) * 50;
      row.bars[i].style.width = Math.max(0, Math.min(100, pct)) + "%";
    }
    row.btn.textContent = "buttons 0x" + f.mask.toString(16) + "  POV " + f.pov;
  });
}

function wireControls(host) {
  for (const sel of host.querySelectorAll("select[data-idx]")) {
    sel.onchange = (e) => { slotOf[+e.target.dataset.idx] = +e.target.value; };
  }
  const lp = host.querySelector("#layout");
  if (lp) {
    lp.onchange = (e) => {
      layout = e.target.value;
      try { localStorage.setItem("benchds.layout", layout); } catch (err) {}
      // Told to the server so it lands in the log and in the terminal. A session
      // where the pad did the wrong thing is diagnosed from that line.
      cmd("layout", "&id=" + layout);
    };
  }
}

function escapeHtml(s) {
  return s.replace(/[&<>"]/g, (c) => ({ "&":"&amp;", "<":"&lt;", ">":"&gt;", '"':"&quot;" }[c]));
}

// ------------------------------------------------------------------ the feed --
const logEl = $("log");
function addLog(line) {
  const atBottom = logEl.scrollHeight - logEl.scrollTop - logEl.clientHeight < 40;
  logEl.textContent += line + "\\n";
  const lines = logEl.textContent.split("\\n");
  if (lines.length > 600) logEl.textContent = lines.slice(lines.length - 600).join("\\n");
  if (atBottom) logEl.scrollTop = logEl.scrollHeight;
}

function render(s) {
  live = s;
  const el = $("state");
  if (s.estop)        { el.textContent = "E-STOPPED"; el.className = "s-es"; }
  else if (s.enabled) { el.textContent = "ENABLED";   el.className = "s-en"; }
  else                { el.textContent = "DISABLED";  el.className = "s-dis"; }
  $("estop").textContent = s.estop ? "CLEAR E-STOP" : "E-STOP";
  $("enable").disabled = s.estop;

  $("st-bus").innerHTML = s.busUp
    ? '<span class="ok">' + escapeHtml(s.bus) + " up</span>"
    : '<span class="bad">' + escapeHtml(s.bus || "(none)") + " DOWN</span>";
  $("st-frames").textContent = (s.rx < 0 ? "?" : s.rx) + " / " + (s.tx < 0 ? "?" : s.tx);
  $("st-mode").textContent = s.mode + "  -  " + s.opmodeName;
  $("st-tick").textContent = s.tickMean.toFixed(1) + " ms mean, " + s.tickMax.toFixed(1) + " ms worst";
  $("st-beat").innerHTML = s.beat
    ? '<span class="ok">alive</span> (' + escapeHtml(s.owner) + ")"
    : '<span class="warn">none</span>';
  $("st-up").textContent = s.up + " s";

  const sig = JSON.stringify(s.opmodes);
  if (sig !== lastOpModeSig) {
    lastOpModeSig = sig;
    const sel = $("opmode");
    sel.innerHTML = '<option value="0">- none -</option>'
      + s.opmodes.map((o) => '<option value="' + o.id + '">'
          + escapeHtml((o.group ? o.group + " / " : "") + o.name)
          + " [" + o.mode.toLowerCase() + "]</option>").join("");
    $("opnote").textContent = s.opmodes.length
      ? s.opmodes.length + " OpMode(s) published by the robot."
      : "The robot has not published any OpModes yet.";
  }
  if (+$("opmode").value !== s.opmode) $("opmode").value = String(s.opmode);
  $("opmode").disabled = s.want;
}

function connect() {
  const es = new EventSource("/events");
  es.addEventListener("state", (e) => { $("link").textContent = ""; render(JSON.parse(e.data)); });
  es.addEventListener("log", (e) => addLog(e.data));
  es.onerror = () => {
    // Cosmetic only. What actually disables the robot when this page stops talking
    // is the heartbeat watchdog in the JVM, not anything decided here.
    $("link").innerHTML = '<span class="bad">connection lost - reconnecting</span>';
    const el = $("state"); el.textContent = "NO LINK"; el.className = "s-off";
  };
}
connect();
</script>
""";
}
