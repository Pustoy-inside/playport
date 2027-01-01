# SPDX-License-Identifier: GPL-3.0-or-later
"""Run with the patched Winios.m as argument. Replay the host focus drain with Wine stubs."""
from pathlib import Path
import subprocess
import sys
import tempfile

source = Path(sys.argv[1]).read_text()
def section(start, end):
    i = source.index(start)
    return source[i:source.index(end, i)]

code = """
#include <stdio.h>
#include <stdlib.h>
#include <pthread.h>
#include <assert.h>
typedef void *HWND;
typedef unsigned int UINT;
typedef int BOOL;
static double CACurrentMediaTime(void) { return 1; }
""" + section("typedef struct { int left, top, right, bottom; } winios_wrect", "/* Give the saved focused child") + section("#define WINIOS_MINIMIZED" if "#define WINIOS_MINIMIZED" in source else "static void winios_drain_focus(int active) {", "/* fx, fy:") + """
#define GAME ((void *)1)
#define DIALOG ((void *)2)
#define VISIBLE 0x10000000u
#define MIN 0x20000000u
static HWND fg;
static unsigned style, extra, pid, minimize, dialog, restores;
HWND get_desktop_window(void) { return (void *)3; }
HWND NtUserGetForegroundWindow(void) { return fg; }
HWND get_active_window(void) { return fg; }
HWND get_focus(void) { return fg; }
int host_pads_release_all(void) { return 0; }
unsigned get_window_thread(HWND h, unsigned *p) { *p = pid; return 1; }
unsigned get_window_long(HWND h, int k) {
    if (h == DIALOG) return k == -16 ? VISIBLE : 0;
    return k == -16 ? style : extra;
}
HWND *list_window_children(HWND h) {
    HWND *a = calloc(3, sizeof(HWND));
    a[0] = GAME;
    if (dialog) a[1] = DIALOG;
    return a;
}
int set_active_window(HWND h, HWND *prev, int mouse, int focus, unsigned thread) {
    fg = h;
    if (minimize) style |= MIN;
    return 1;
}
int set_foreground_window(HWND h, int mouse, int internal) { fg = h; return 1; }
int NtUserShowWindowAsync(HWND h, int cmd) {
    assert(!pthread_mutex_trylock(&g_focus_lock));
    pthread_mutex_unlock(&g_focus_lock);
    assert(h == GAME && cmd == 9 && (style & MIN));
    restores++;
    style &= ~MIN;
    fg = h;
    return 1;
}
static void lose(unsigned initial) {
    fg = GAME; style = initial; pid = 7; extra = dialog = restores = 0;
    winios_drain_focus(0);
}
int main(void) {
    minimize = 1;
    lose(VISIBLE); winios_drain_focus(1);
    if (restores != 1 || fg != GAME || (style & MIN)) return 42;
    winios_drain_focus(1); assert(restores == 1);
    lose(VISIBLE | MIN); winios_drain_focus(1); assert(!restores);
    lose(VISIBLE); pid++; winios_drain_focus(1); assert(!restores);
    lose(VISIBLE); style = MIN; winios_drain_focus(1); assert(!restores);
    lose(VISIBLE); style |= 0x08000000; winios_drain_focus(1); assert(!restores);
    lose(VISIBLE); extra = 0x08000000; winios_drain_focus(1); assert(!restores);
    lose(VISIBLE); dialog = 1; winios_drain_focus(1); assert(!restores && fg == DIALOG);
    lose(VISIBLE); fg = DIALOG; winios_drain_focus(1); assert(!restores && fg == DIALOG);
    minimize = 0;
    lose(VISIBLE); style |= MIN; winios_drain_focus(1); assert(!restores);
    lose(VISIBLE); winios_drain_focus(1); assert(!restores && fg == GAME);
    puts("PASS focus drain and exclusions");
}
"""
Path(".work").mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(dir=".work") as tmp:
    exe = Path(tmp) / "focus"
    subprocess.run(["cc", "-std=c11", "-pthread", "-Iapp/Sources/HostIO/include",
                    "app/Sources/HostIO/hio_focus.c", "-x", "c", "-", "-o", str(exe)],
                   input=code, text=True, check=True)
    sys.exit(subprocess.run([str(exe)]).returncode)
