# WayStep Activity Monitor

`waystep-activity-monitor` is Windows 2000's Task Manager for WayStep,
drawn with WayStep's toolkit in the same look as the control centre.

| Tab | What it shows |
| --- | --- |
| Applications | The windows open on the desktop, through wlr-foreign-toplevel-management. End Task closes one, Switch To (or a double click) brings it forward, and New Task starts a command with the shell. |
| Processes | Every process with its name, PID, share of all the processors, processor time and memory. Click a title to sort by it, again to reverse; drag the edge between titles to resize a column. End Process (or Delete) asks first, sends SIGTERM, and SIGKILL if the process has not ended three seconds later. |
| Performance | The processors' use now and over time, memory's, and the totals, physical memory, commit charge and kernel memory in KiB. Kernel times adds the kernel's share as a red line; One graph per CPU shows each processor's. Update speed samples every half second, second or four seconds, or pauses. |

A status bar shows the number of processes and the processor and memory
use. Ctrl+Tab and Ctrl+Shift+Tab change tabs, and F5 samples at once.
`--tab applications|processes|performance` opens on a tab.

The figures come from `/proc`, read with Linux's meanings: processor use
counts waiting for the disk as idle, as Windows does; memory in use is
`MemTotal - MemAvailable`; the system cache is buffers and page cache;
paged kernel memory is reclaimable slab, and nonpaged the rest of the
slab, kernel stacks and page tables. Handles are the files open on the
whole machine. A process's name is the kernel's, completed from its
command line when the kernel cut it at 15 bytes. The System Idle Process
row shows the processors' idle time.

## Building

It builds against a WayStep source tree beside this one (`../waystep`,
see `build.zig.zon`), whose `src/toolkit.zig` provides the widgets and
fonts. Beyond WayStep's own requirements it needs `wayland-client` and
`wayland-protocols`.

```sh
zig build -Doptimize=ReleaseSafe --prefix /usr/local install
```

Built with ReleaseSafe it uses about 0.2 % of one processor while it
shows, at the normal speed with 500 processes, and about 15 MB of memory.

## Testing

`zig build test` runs the unit tests: the `/proc` parsers, the graph and
meter, sorting, and the number formats. `scripts/ui-test.sh` drives the
window in a headless WayStep: it sorts the process list, ends processes
(one ignoring SIGTERM), cancels the dialog and turns on the Performance
options. `scripts/capture.sh` captures each tab; `OUTPUTS=1280x1024@2`
captures them at scale 2. Both need WayStep built in `../waystep/zig-out`
and write captures to `.amp/in/artifacts`.

Its icon, in `data/icons`, is drawn in the style of WayStep's own icons
and installs into the hicolor theme at 64, 128 and 256 pixels.

Licence: GPL-2.0-or-later, like WayStep, icon included. See `COPYING`.
