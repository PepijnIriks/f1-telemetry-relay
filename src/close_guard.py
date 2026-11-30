"""
Closing the collector's window (instead of Ctrl+C), logging off or shutting down: Windows then gives the
program a few seconds. In that time the data that did not reach the database yet is saved on this PC
(data/spool), so it is sent the next time the collector runs and nothing gets lost.
"""
import sys


class CloseGuard:
    def __init__(self):
        self.before_exit = None       # set by collector.py: saves unsent data to disk

    def install(self):
        if sys.platform == "win32":
            self._install_close_handler()

    def _install_close_handler(self):
        try:
            import ctypes
            HANDLER = ctypes.WINFUNCTYPE(ctypes.c_int, ctypes.c_uint)

            def handler(event):
                if event in (2, 5, 6):    # window closed, log off, shut down
                    if self.before_exit:
                        try:
                            self.before_exit()
                        except Exception:
                            pass
                    return 1
                return 0                  # Ctrl+C goes through KeyboardInterrupt as usual

            self._handler = HANDLER(handler)   # keep a reference, otherwise Python garbage-collects it
            ctypes.windll.kernel32.SetConsoleCtrlHandler(self._handler, True)
        except Exception:
            pass
