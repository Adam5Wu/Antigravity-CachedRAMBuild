"""PlatformIO pre-script adapter that routes C/C++/ASPP compilations through ccache.

Inserted opt-in via PLATFORMIO_EXTRA_SCRIPTS (prefixed with 'pre:') by
Invoke-CachedBuild.ps1 / Enter-BuildEnv.ps1. Leaves $CC, $CXX, and $AS
untouched so framework scripts (e.g. esp8266-rtos-sdk.py) that derive objdump
or preprocess linker scripts from $CC continue working unmodified.
"""

import os
import shlex
import shutil

Import("env")  # noqa: F821  (provided by SCons/PlatformIO)


def _extract_first_token(cmd_str):
    try:
        tokens = shlex.split(cmd_str, posix=False)
        if tokens:
            return tokens[0].strip('"\'').lower()
    except ValueError:
        pass
    if cmd_str.startswith('"'):
        end_q = cmd_str.find('"', 1)
        if end_q != -1:
            return cmd_str[1:end_q].lower()
    elif cmd_str.startswith("'"):
        end_q = cmd_str.find("'", 1)
        if end_q != -1:
            return cmd_str[1:end_q].lower()
    return cmd_str.split(None, 1)[0].strip('"\'').lower()


def _resolve_ccache_exe():
    for env_var in ("CRB_CCACHE_EXE", "WIN11DEV_CCACHE_EXE"):
        candidate = (os.environ.get(env_var) or "").strip().strip('"')
        if candidate and os.path.isfile(candidate):
            return os.path.normpath(candidate)

    which_path = shutil.which("ccache") or ""
    if which_path and os.path.isfile(which_path):
        return os.path.normpath(which_path)

    return ""


def _enable_ccache():
    if (os.environ.get("CCACHE_DISABLE") or "").strip() == "1":
        return

    if hasattr(env, "IsIntegrationDump") and env.IsIntegrationDump():  # noqa: F821
        return

    ccache_exe = _resolve_ccache_exe()
    if not ccache_exe:
        return

    # Escape '$' for SCons variable expansion safety
    scons_ccache = ccache_exe.replace("$", "$$")
    prefix = '"{}" '.format(scons_ccache)
    for var_name in ("CCCOM", "CXXCOM", "ASPPCOM"):
        current = env.get(var_name)  # noqa: F821
        if not current or not isinstance(current, str):
            continue
        stripped = current.lstrip()
        if not stripped:
            continue
        first_tok = _extract_first_token(stripped)
        if stripped.startswith(prefix) or "ccache" in os.path.basename(first_tok):
            continue
        env.Replace(**{var_name: prefix + current})  # noqa: F821


_enable_ccache()
