# SPDX-License-Identifier: GPL-3.0-only
"""Windows MSVC and .NET Framework 4.8 C# 5 compiler helpers for native builds."""
from pathlib import Path
import os
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True


def run_msvc(builder, label, arguments):
    installer = Path(os.environ["ProgramFiles(x86)"]) / "Microsoft Visual Studio/Installer/vswhere.exe"
    vs = Path(builder.run(
        "find-visual-studio-" + label,
        [installer, "-latest", "-products", "*", "-requires",
         "Microsoft.VisualStudio.Component.VC.Tools.x86.x64", "-property", "installationPath"],
    ).decode("utf-8-sig").strip())
    if not vs.is_dir():
        raise ValueError("Visual Studio C++ x64 tools are required")
    compilers = sorted((vs / "VC/Tools/MSVC").glob("*/bin/Hostx64/x64/cl.exe"))
    if not compilers:
        raise ValueError("MSVC cl.exe is unavailable")
    compiler = compilers[-1]
    rsp = builder.output / (label + ".rsp")
    rsp.write_text("\n".join(subprocess.list2cmdline([str(a)]) for a in arguments) + "\n", encoding="utf-16")
    cmd = builder.output / (label + ".cmd")
    # All paths are our immutable checkout or a trusted vswhere result. A
    # response file keeps compiler inputs out of cmd.exe's command syntax.
    for path in [vs, compiler, rsp]:
        if any(ch in str(path) for ch in '\r\n%!&|<>^"'):
            raise ValueError("Unsupported shell metacharacter in native tool path")
    cmd.write_text(
        '@echo off\ncall "' + str(vs / "Common7/Tools/VsDevCmd.bat") +
        '" -arch=x64 -host_arch=x64 >nul\nif errorlevel 1 exit /b 1\n"' +
        str(compiler) + '" @"' + str(rsp) + '"\nexit /b %errorlevel%\n',
        encoding="utf-8",
    )
    recorded_inputs = []
    for path in [cmd, rsp]:
        recorded = builder.evidence / path.name
        shutil.copy2(path, recorded)
        recorded_inputs.append(recorded)
    builder.run(label, [os.environ.get("COMSPEC", "cmd.exe"), "/d", "/c", str(cmd)],
                cwd=builder.output, command_inputs=recorded_inputs)


def run_csharp(builder, root, label, sources, main, target, write_update_resource_fn):
    refs = Path(os.environ["ProgramFiles(x86)"]) / "Reference Assemblies/Microsoft/Framework/.NETFramework/v4.8"
    compiler = Path(os.environ["SystemRoot"]) / "Microsoft.NET/Framework64/v4.0.30319/csc.exe"
    if not compiler.is_file() or not refs.is_dir():
        raise ValueError(".NET Framework 4.8 x64 compiler/reference assemblies required")
    argv = [
        compiler, "/nologo", "/noconfig", "/nostdlib+", "/langversion:5", "/platform:x64",
        "/optimize+", "/target:" + target, "/main:" + main, "/out:" + str(builder.output / (label + ".exe")),
    ]
    builder.input(root / "scripts/native_updates.py")
    builder.input(root / "packaging/updates/native-publisher.json")
    update_config = builder.output / "native-update-config.txt"
    write_update_resource_fn(update_config)
    argv.append("/resource:" + str(update_config) + ",KnotNativeUpdateConfig")
    for name in ["mscorlib", "System", "System.Core", "System.Security", "System.Drawing", "System.Windows.Forms"]:
        argv.append("/reference:" + str(refs / (name + ".dll")))
    if target == "winexe":
        argv.extend([
            "/win32icon:" + str(builder.input(root / "Assets/Brand/AppIcon.ico")),
            "/win32manifest:" + str(builder.input(root / "native-engine/windows/Native.manifest")),
        ])
    argv.extend(builder.input(p) for p in sources)
    builder.run("compile-" + label, argv, command_inputs=[update_config])
    return builder.output / (label + ".exe")
