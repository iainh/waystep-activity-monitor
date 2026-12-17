# WayStep Activity Monitor

`waystep-activity-monitor` is Windows 2000's Task Manager for WayStep,
with the Networking tab and User Name column Windows XP added and
Disks and Power tabs, drawn with WayStep's toolkit in the same look as the control
centre.

| Tab | What it shows |
| --- | --- |
| Applications | The windows open on the desktop, each with its program's icon, through wlr-foreign-toplevel-management. End Task closes one, Switch To (or a double click) brings it forward, and New Task starts a command with the shell. A right click on a window opens a menu: Switch To, Minimize or Restore, Maximize or Restore Size, End Task, Go To Process, and Get Info. The compositor does not say which process owns a window, so Go To Process and Get Info pick a process named after the window's app ID or its desktop entry's command, preferring the one that started the others. |
| Processes | Every process with its program's icon (from its desktop entry, else a plain window), name, user, PID, share of all the processors, processor time and memory. Click a title to sort by it, again to reverse; drag the edge between titles, where the pointer becomes a resize arrow, to resize a column. Select Columns adds each process's state (Running, Sleeping, Disk Wait, Stopped, Zombie and so on), nice value, thread count and parent's PID, or hides any column but Image Name; columns wider than the list scroll sideways. Show tree puts each process under its parent, siblings in the sort order. My processes hides the processes other users run, leaving those of the user running the monitor. End Process (or Delete) asks first, sends SIGTERM, and SIGKILL if the process has not ended three seconds later; End Process Tree (or Shift+Delete) does the same to the process and every process under it, parents first so none starts a child in place of one ended. A right click on a process opens a menu: End Process, End Process Tree, Kill Now (SIGKILL, after asking), Suspend or Resume (SIGSTOP and SIGCONT), Hang Up (SIGHUP, which makes many daemons reload) and Interrupt (SIGINT), and Task Manager's five priorities as nice values (-10, -5, 0, 5 and 19), with a check beside the nearest to the process's own. When the kernel refuses one of these, as it does for another user's process or for raising a priority, which needs CAP_SYS_NICE, the monitor asks again as administrator, as macOS's Activity Monitor does: it runs its helper with `pkexec`, whose polkit prompt the session's agent shows, while the list goes on updating. Cancelling the prompt does nothing; if the helper fails too, the message says why. The monitor and the compositor cannot be suspended, as nothing could resume them from the desktop. Get Info, at the end of the menu, opens a window with the process's path, command line, working folder, parent, start time, peak and swapped memory, its open files, the libraries and other files mapped into it, its environment variables, and its resource limits. Another user's process shows only what the kernel lets anyone read, which includes its limits but not its environment. |
| Performance | The processors' use now and over time, memory's, and the totals, physical memory, commit charge and kernel memory in KiB. Kernel times adds the kernel's share as a red line; One graph per CPU shows each processor's. Below them, Linux's load average and a graph of pressure stalls: the share of each sample in which some task waited for a processor, for memory or for I/O (`/proc/pressure`), scaled to a round percentage above the highest. Update speed samples every half second, second or four seconds, or pauses. |
| Networking | A graph of each adapter's bytes received and sent, scaled to a round figure above what it carried, over a table of the adapters with their use of the link, link speed, rates and state. The loopback adapter is left out. |
| Disks | A graph of each disk's active time over a table of the disks with their model, active time, read and write rates and capacity. Partitions, loop devices, RAM disks and drives without media are left out. |
| Power | A graph of the power each source gives or measures, scaled to a round number of watts above its highest, over a table of the batteries, AC adapters and power sensors with their state, power, charge, time left, health, charge cycles and temperature. USB-C ports show while something is plugged in. |

On Networking, Disks and Power the first three devices have graphs (on
Power, the first three that carried any power); selecting one in the
table gives it the graphs alone, and Escape gives them back.
A status bar shows the number of processes and the processor and memory
use. Ctrl+Tab and Ctrl+Shift+Tab change tabs, and F5 samples at once.
`--tab applications|processes|performance|networking|disks|power` opens
on a tab.

The figures come from `/proc`, read with Linux's meanings: processor use
counts waiting for the disk as idle, as Windows does; memory in use is
`MemTotal - MemAvailable`; the system cache is buffers and page cache;
paged kernel memory is reclaimable slab, and nonpaged the rest of the
slab, kernel stacks and page tables. Handles are the files open on the
whole machine. A process's name is the kernel's, completed from its
command line when the kernel cut it at 15 bytes, and follows it when it
runs another program. Its user is the owner of its `/proc` directory,
which follows its effective user, looked at again every eight samples.
An adapter's utilization is the bytes it received and sent against its
link speed, shown only when the driver gives a speed (Wi-Fi drivers often
do not). A disk's active time is the share of the time it had requests
in flight (`/proc/diskstats`' I/O milliseconds). The System Idle Process
row shows the processors' idle time.

Power comes from `/sys/class/power_supply` and the labelled power
readings in `/sys/class/hwmon`, which any user can read. A battery's
health is its full energy (or charge) against its design's, and its
time left is the driver's, else what is left at the rate it flows; power
is shown whichever way it flows, as drivers differ in its sign. Hwmon
readings of a power supply, and those labelled "Battery …" or "AC …"
beside a battery or adapter, which measure the same power, are left
out, as are the dozens Apple's SMC names only by key ("SMC PP0b"). On
an Apple Silicon Mac each battery figure takes the SMC about 0.2 ms, so
the battery's whole record is read every eighth sample and its state
and power in between, and the sensors are looked for every 64th, which
adds about 1.5 ms to a sample. Intel's and AMD's processor energy
counters (RAPL, in `/sys/class/powercap`) are not read, as only root
can read them.

## Building

It builds against [wstk](https://github.com/iainh/wstk), the WayStep Toolkit, which `zig build`
fetches at the version `build.zig.zon` pins (`zig build --fork=../wstk`
uses a checkout instead) and which provides the widgets and fonts, and
reads one protocol from a WayStep source tree beside it (`../waystep`).
Beyond their requirements it needs `wayland-client` and
`wayland-protocols`.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

This installs, beside the program, its root helper as
`libexec/waystep-activity-monitor-helper` and the polkit action that lets
`pkexec` run it, `org.waystep.activity-monitor.manage-processes`, as
`share/polkit-1/actions/org.waystep.activity-monitor.policy`, which names
the helper by its installed path. Active sessions are asked for an
administrator's password once, kept for a few minutes. The helper takes
only `signal PID STARTTIME SIG` and `renice PID STARTTIME NICE`, where
STARTTIME is field 22 of `/proc/PID/stat`; it holds the process with a
pidfd, reads its start time again, and refuses if it differs, so a PID
used again by another process is never hit. It also refuses PID 1 and
below, signals other than those the menu sends (TERM, KILL, STOP, CONT,
HUP and INT), nice values outside -20 to 19, and anything malformed, each
with its own exit status. It links no toolkit and no libc.

Built with ReleaseSafe, at the normal speed with 500 processes, a sample
takes about 2 ms and a frame 2.5 ms, and it uses about 15 MB of memory.

## Testing

`zig build test` runs the unit tests: the `/proc` and `/sys` parsers, the helper's checks of its command line, the graph and
meter, sorting, and the number formats. `scripts/ui-test.sh` drives the
window in a headless WayStep: it sorts the process list, ends processes
(one ignoring SIGTERM) and a process tree, suspends, resumes and
lowers the priority of one from its menu, raises it through a stand-in for `pkexec` (`WAYSTEP_ACTIVITY_MONITOR_PKEXEC`) that records the helper's command line and then cancels or runs it unprivileged, opens its Get Info, cancels the dialog, turns on the Performance
options, and selects a disk and a power source. `scripts/capture.sh` captures each tab; `OUTPUTS=1280x1024@2`
captures them at scale 2, and `TABS="disks"` only the tabs named. Both need WayStep built in `../waystep/zig-out`
and write captures to `.amp/in/artifacts`.

Its icon, in `data/icons`, is drawn in the style of WayStep's own icons
and installs into the hicolor theme at 64, 128 and 256 pixels.

Licence: GPL-2.0-or-later, like WayStep, icon included. See `COPYING`.
