import ctypes, fcntl, json, os, pty, select, signal, statistics, struct, subprocess, sys, tempfile, termios, threading, time

MODE, MAIN, BRANCH, CORE, ROM = sys.argv[1:6]
SECONDS = float(sys.argv[6]) if len(sys.argv) > 6 else 15
lib = ctypes.CDLL(None)


class Timebase(ctypes.Structure):
    _fields_ = [("numer", ctypes.c_uint32), ("denom", ctypes.c_uint32)]


tb = Timebase()
lib.mach_timebase_info(ctypes.byref(tb))


def usage(pid):
    buf = (ctypes.c_uint64 * 37)()
    if lib.proc_pid_rusage(pid, 4, buf) != 0:
        raise OSError(f"no usage for {pid}")
    return (buf[2] + buf[3]) * tb.numer / tb.denom, buf[31], buf[32]


class Run:
    def __init__(self, exe, args, pads, root):
        self.fifo = None
        source = pads
        if pads in ("virtual", "joystick"):
            source = f"{root}/pads"
            os.mkfifo(source)
            self.fifo = os.open(source, os.O_RDWR)
            os.write(self.fifo, b"connect 1 Bench Pad\n" if pads == "virtual" else b"joystick 1 Bench Pad\n")
        env = {"TERM": "xterm-256color", "COLORTERM": "truecolor", "HOME": os.environ["HOME"], "REMOO_RUNTIME_DIR": f"{root}/r",
               "__CF_USER_TEXT_ENCODING": os.environ.get("__CF_USER_TEXT_ENCODING", f"{os.getuid():#x}:0x0:0x0")}
        if source:
            env["REMOO_TEST_GAMEPADS"] = source
        argv = [exe, "play", ROM, "--core", CORE, "--option", "remoo_test_tone=off", "--renderer", "ascii", "--keyboard", "kitty",
                "--no-config", "--no-audio", "--log-file", f"{root}/log", *args]
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        self.master = master
        self.began = time.perf_counter()
        self.proc = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=slave, env=env, start_new_session=True)
        os.close(slave)

    def read_until(self, t, marker=None):
        seen = b""
        while (left := t - time.perf_counter()) > 0:
            if select.select([self.master], [], [], left)[0]:
                seen = seen[-64:] + os.read(self.master, 65536)
                if marker and marker in seen:
                    return time.perf_counter() - self.began
        return None

    def end(self):
        self.proc.send_signal(signal.SIGTERM)
        give_up = time.perf_counter() + 5
        while self.proc.poll() is None:
            if time.perf_counter() > give_up:
                self.proc.kill()
            self.read_until(time.perf_counter() + 0.01)
        os.close(self.master)
        if self.fifo:
            os.close(self.fifo)


def cpu(name, exe, pads, args, play, unfocus, out, press=False):
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="rb") as root:
        r = Run(exe, args, pads, root)
        r.read_until(r.began + 3)
        if unfocus:
            os.write(r.master, b"\x1b[O")
            r.read_until(time.perf_counter() + 1)
        if press:
            os.write(r.fifo, b"press 1 j01\nrelease 1 j01\n")
            r.read_until(time.perf_counter() + 1)
        before, t0 = usage(r.proc.pid), time.perf_counter()
        down = False
        while time.perf_counter() - t0 < SECONDS:
            if play:
                down = not down
                os.write(r.fifo, b"press 1 east\n" if down else b"release 1 east\n")
            r.read_until(time.perf_counter() + 0.1)
        after, wall = usage(r.proc.pid), time.perf_counter() - t0
        r.end()
        log = open(f"{root}/log").read()
        ns, ins, cyc = (b - a for a, b in zip(before, after))
        out.append({"case": name, "cpu_percent": ns / wall / 1e7, "mcycles_per_s": cyc / wall / 1e6, "minstructions_per_s": ins / wall / 1e6,
                    "sdl_started": "SDL started" in log, "gamepads": log.count("info(gamepad): connected")})


def cpu_all():
    debug = ["--log.level", "debug"]
    cases = [
        ("main", MAIN, None, debug, False, False),
        ("gamepads off in config", BRANCH, None, debug + ["--input.gamepad.enabled", "false"], False, False),
        ("none connected", BRANCH, None, debug, False, False),
        ("one idle", BRANCH, "virtual", debug, False, False),
        ("one idle, no focus", BRANCH, "virtual", debug, False, True),
        ("one in play", BRANCH, "virtual", debug, True, False),
    ]
    cpu_rounds(cases)


def cpu_joystick():
    debug = ["--log.level", "debug"]
    cpu_rounds([
        ("none connected", BRANCH, None, debug, False, False),
        ("one idle", BRANCH, "virtual", debug, False, False),
        ("joystick, not pressed yet", BRANCH, "joystick", debug, False, False),
        ("joystick, pressed once", BRANCH, "joystick", debug, False, False, True),
    ])


def cpu_rounds(cases):
    for _ in range(3):
        out = []
        threads = [threading.Thread(target=cpu, args=(*c[:6], out, *c[6:])) for c in cases]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        for c in cases:
            print(json.dumps(next(o for o in out if o["case"] == c[0])), flush=True)


def start_all():
    exes = {"main": (MAIN, []), "branch": (BRANCH, []), "branch, gamepads off": (BRANCH, ["--input.gamepad.enabled", "false"])}
    version = {k: [] for k in ("main", "branch")}
    frame = {k: [] for k in exes}
    for i in range(210):
        for k in sorted(version, reverse=i % 2 == 1):
            t = time.perf_counter()
            subprocess.run([exes[k][0], "--version"], stdout=subprocess.DEVNULL, check=True)
            version[k].append(time.perf_counter() - t)
    for i in range(33):
        for k in sorted(exes, reverse=i % 2 == 1):
            with tempfile.TemporaryDirectory(dir="/tmp", prefix="rb") as root:
                r = Run(exes[k][0], exes[k][1], None, root)
                took = r.read_until(r.began + 10, b"\x1b[38;2;")
                r.end()
                if took is None:
                    raise SystemExit(f"{k}: nothing drawn")
                frame[k].append(took)
    for what, runs, skip in (("--version", version, 10), ("play to first picture", frame, 3)):
        for k, v in runs.items():
            v = sorted(x * 1000 for x in v[skip:])
            print(json.dumps({"what": what, "remoo": k, "runs": len(v), "min_ms": round(v[0], 2), "median_ms": round(statistics.median(v), 2),
                              "p95_ms": round(v[int(len(v) * 0.95)], 2)}))


{"cpu": cpu_all, "joystick": cpu_joystick, "start": start_all}[MODE]()
