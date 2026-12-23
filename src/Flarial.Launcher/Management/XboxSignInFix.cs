using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Threading.Tasks;

namespace Flarial.Launcher.Management;

static class XboxSignInFix
{
    const int ERROR_CANCELLED = 1223;

    // Runs from the launcher's package folder, which other programs can't change.
    static readonly string s_script = Path.Combine(AppContext.BaseDirectory, "xbox-signin-fix.ps1");
    static readonly string s_powerShell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");

    internal static async Task RunAsync()
    {
        try
        {
            using var process = Process.Start(new ProcessStartInfo(s_powerShell)
            {
                Verb = "runas",
                UseShellExecute = true,
                Arguments = $"-NoProfile -ExecutionPolicy Bypass -File \"{s_script}\""
            });
            if (process is { }) await process.WaitForExitAsync();
        }
        catch (Win32Exception exception) when (exception.NativeErrorCode is ERROR_CANCELLED) { }
    }
}
