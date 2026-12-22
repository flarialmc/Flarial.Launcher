<#
Gets Xbox sign-in working again while some of Microsoft's device sign-in servers are down.

Windows signs in to Xbox through device.auth.xboxlive.com. DNS gives out one of its servers at a time, and during an
outage it can keep giving out servers that hang. This script points that name at itself with a line in the hosts file and
passes each connection on to whichever of Microsoft's servers answers first. The connection stays encrypted between Windows
and Microsoft, so the script can't read or change it. The line is removed when the script finishes, when its window is
closed, or at the next sign-in to Windows.

Right-click the file and choose "Run with PowerShell". It asks for administrator rights to edit the hosts file.
#>
param(
    [ValidateRange(1, 120)][int]$Minutes = 15,
    [switch]$RemoveOnly,
    [int]$RemoveAfterProcess
)

$ErrorActionPreference = 'Stop'
$hostName = 'device.auth.xboxlive.com'
$servers = '20.201.192.98', '20.201.200.92', '40.90.8.153', '40.90.8.158'
# its own loopback address, so a local web server on 127.0.0.1 doesn't get in the way
$relayAddress = '127.76.84.1'
$marker = '# Flarial Xbox sign-in fix'
$hostsFile = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$runOnce = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
# keeps every byte of the hosts file as it was, whatever its encoding
$bytesAsText = [Text.Encoding]::GetEncoding(28591)

function Set-HostsLine([string]$address) {
    for ($attempt = 1; ; $attempt++) {
        try {
            $text = $bytesAsText.GetString([IO.File]::ReadAllBytes($hostsFile))
            $new = [regex]::Replace($text, '(\r?\n)?[^\r\n]*' + [regex]::Escape($marker), '')
            if ($address) { $new += "`r`n$address $hostName $marker" }
            if ($new -cne $text) { [IO.File]::WriteAllBytes($hostsFile, $bytesAsText.GetBytes($new)) }
            break
        }
        catch {
            if ($attempt -ge 10) { throw }
            Start-Sleep -Milliseconds 300
        }
    }
    & (Join-Path $env:SystemRoot 'System32\ipconfig.exe') /flushdns | Out-Null
}

function Remove-Fix {
    Set-HostsLine $null
    Remove-ItemProperty -Path $runOnce -Name 'FlarialXboxSignInFix' -ErrorAction SilentlyContinue
}

$identity = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Minutes $Minutes"
    if ($RemoveOnly) { $arguments += ' -RemoveOnly' }
    Start-Process $powerShell -Verb RunAs -ArgumentList $arguments
    return
}

if ($RemoveAfterProcess) {
    Wait-Process -Id $RemoveAfterProcess -ErrorAction SilentlyContinue
    Remove-Fix
    return
}
if ($RemoveOnly) {
    Remove-Fix
    Write-Host 'Removed. Windows is using its normal Xbox servers.'
    return
}

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;

public class XboxRelay : IDisposable
{
    const int Rounds = 3, StaggerMs = 700, AttemptMs = 8000;
    readonly TcpListener listener;
    readonly string[] servers;
    public int Connected, Unanswered;

    public XboxRelay(string address, string[] servers)
    {
        this.servers = servers;
        listener = new TcpListener(IPAddress.Parse(address), 443);
        listener.Start();
        var accepting = Accept();
    }

    public void Dispose() { listener.Stop(); }

    async Task Accept()
    {
        while (true)
        {
            TcpClient client;
            try { client = await listener.AcceptTcpClientAsync(); }
            catch (Exception) { return; }
            var relaying = Relay(client);
        }
    }

    async Task Relay(TcpClient client)
    {
        using (client)
        {
            try
            {
                var local = client.GetStream();
                var hello = await ReadRecord(local);
                if (hello == null) return;
                var answer = await FirstAnswer(hello);
                if (answer == null) { Interlocked.Increment(ref Unanswered); return; }
                Interlocked.Increment(ref Connected);
                using (answer.Server)
                {
                    var remote = answer.Server.GetStream();
                    await local.WriteAsync(answer.Data, 0, answer.Data.Length);
                    await Task.WhenAny(local.CopyToAsync(remote), remote.CopyToAsync(local));
                }
            }
            catch (Exception) { } // either side closed the connection
        }
    }

    class Answer { public TcpClient Server; public byte[] Data; }

    // Sends the same TLS hello to one server after another until one replies to it.
    async Task<Answer> FirstAnswer(byte[] hello)
    {
        var random = new Random();
        var order = servers.OrderBy(server => random.Next()).ToArray();
        var clients = new List<TcpClient>();
        var running = new List<Task<Answer>>();
        Answer answer = null;
        var started = 0;
        var next = Task.Delay(0);
        while (answer == null && (started < order.Length * Rounds || running.Count > 0))
        {
            if (started < order.Length * Rounds && next.IsCompleted)
            {
                var server = new TcpClient();
                clients.Add(server);
                running.Add(Ask(server, order[started++ % order.Length], hello));
                next = Task.Delay(StaggerMs);
            }
            IEnumerable<Task> waiting = running;
            if (started < order.Length * Rounds) waiting = waiting.Concat(new[] { next });
            var attempt = await Task.WhenAny(waiting) as Task<Answer>;
            if (attempt == null) continue;
            running.Remove(attempt);
            answer = attempt.Result;
        }
        foreach (var client in clients) if (answer == null || client != answer.Server) client.Close();
        return answer;
    }

    static async Task<Answer> Ask(TcpClient server, string address, byte[] hello)
    {
        var reply = Reply(server, address, hello);
        if (await Task.WhenAny(reply, Task.Delay(AttemptMs)) != reply) { server.Close(); return null; }
        return reply.Result == null ? null : new Answer { Server = server, Data = reply.Result };
    }

    static async Task<byte[]> Reply(TcpClient server, string address, byte[] hello)
    {
        try
        {
            await server.ConnectAsync(address, 443);
            await server.GetStream().WriteAsync(hello, 0, hello.Length);
            return await ReadRecord(server.GetStream());
        }
        catch (Exception) { return null; }
    }

    // One TLS handshake record, or null if the other side sent anything else.
    static async Task<byte[]> ReadRecord(NetworkStream stream)
    {
        var header = await ReadExactly(stream, 5);
        if (header == null || header[0] != 22) return null;
        var body = await ReadExactly(stream, header[3] << 8 | header[4]);
        return body == null ? null : header.Concat(body).ToArray();
    }

    static async Task<byte[]> ReadExactly(NetworkStream stream, int count)
    {
        var data = new byte[count];
        for (var read = 0; read < count;)
        {
            var received = await stream.ReadAsync(data, read, count - read);
            if (received == 0) return null;
            read += received;
        }
        return data;
    }
}
'@

function Test-Enter {
    try { while ([Console]::KeyAvailable) { if ([Console]::ReadKey($true).Key -eq 'Enter') { return $true } } }
    catch [InvalidOperationException] { } # no keyboard attached
    return $false
}

Remove-Fix
$ownEntry = '(?im)^[ \t]*[0-9a-f:.]+[ \t][^#\r\n]*' + [regex]::Escape($hostName)
if ($bytesAsText.GetString([IO.File]::ReadAllBytes($hostsFile)) -match $ownEntry) {
    Write-Host "Your hosts file already has its own entry for $hostName. Remove it and run this again."
    return
}

$relay = New-Object XboxRelay($relayAddress, $servers)
$command = "`"$powerShell`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PSCommandPath`""
New-ItemProperty -Path $runOnce -Name 'FlarialXboxSignInFix' -Value "$command -RemoveOnly" -Force | Out-Null
Start-Process $powerShell -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -RemoveAfterProcess $PID"

try {
    Set-HostsLine $relayAddress
    Write-Host 'Ready. Keep this window open, then open Minecraft and sign in.'
    Write-Host 'If sign-in fails, try it again: some attempts still fail while the servers are overloaded.'
    Write-Host 'Press Enter here once you are signed in.'
    $connected = $unanswered = 0
    $end = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $end -and -not (Test-Enter)) {
        Start-Sleep -Milliseconds 200
        if ($relay.Connected -ne $connected) {
            $connected = $relay.Connected
            Write-Host "$(Get-Date -Format T)  Reached an Xbox sign-in server."
        }
        if ($relay.Unanswered -ne $unanswered) {
            $unanswered = $relay.Unanswered
            Write-Host "$(Get-Date -Format T)  No Xbox sign-in server answered. Try signing in again."
        }
    }
}
finally {
    Remove-Fix
    $relay.Dispose()
    Write-Host 'Done. Windows is using its normal Xbox servers again.'
}
