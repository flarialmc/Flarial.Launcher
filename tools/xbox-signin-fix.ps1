<#
Gets Xbox sign-in working again while some of Microsoft's sign-in servers are down.

Signing in needs two services:

  title.mgt.xboxlive.com    lists of which services Windows and each game can sign in to
  device.auth.xboxlive.com  signs the PC in

DNS gives out one server at a time for each, and during an outage it can keep giving out servers that hang. This script
points both names at itself with lines in the hosts file and passes each connection on to whichever of Microsoft's
servers answers first. Those connections stay encrypted between Windows and Microsoft, so it can't read or change them.

If no title.mgt server answers, the script sends Windows saved copies of Microsoft's lists. Windows only accepts them
from a trusted certificate, so the script makes one on this PC that is valid for that single name for a few hours
and can't be used to sign others. The request for a game's list includes an Xbox sign-in token. When the script answers
that request itself, it ignores the token: it isn't saved, shown or sent anywhere.

The hosts lines and the certificate are removed when the script finishes, when its window is closed, or at the next
sign-in to Windows.

Right-click the file and choose "Run with PowerShell". It asks for administrator rights to make these changes.
#>
param(
    [ValidateRange(1, 120)][int]$Minutes = 15,
    [switch]$RemoveOnly,
    [int]$RemoveAfterProcess
)

$ErrorActionPreference = 'Stop'
$deviceHost = 'device.auth.xboxlive.com'
$titleHost = 'title.mgt.xboxlive.com'
$deviceServers = '20.201.192.98', '20.201.200.92', '40.90.8.153', '40.90.8.158'
$titleServers = '20.201.214.0', '13.69.141.149'
# their own loopback addresses, so a local web server on 127.0.0.1 doesn't get in the way
$deviceRelay = '127.76.84.1'
$titleRelay = '127.76.84.2'
$marker = '# Flarial Xbox sign-in fix'
$certificateName = 'CN=Flarial Xbox sign-in fix'
$hostsFile = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
$powerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$runOnce = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
# the clean-up runs from this copy, because the original can move or be changed. Only administrators can write here.
$cleanupFolder = Join-Path $env:ProgramFiles 'Flarial Xbox sign-in fix'
$cleanupScript = Join-Path $cleanupFolder 'xbox-signin-fix.ps1'
# keeps every byte of the hosts file as it was, whatever its encoding
$bytesAsText = [Text.Encoding]::GetEncoding(28591)

function Set-HostsLines([string[]]$lines) {
    for ($attempt = 1; ; $attempt++) {
        try {
            $text = $bytesAsText.GetString([IO.File]::ReadAllBytes($hostsFile))
            $new = [regex]::Replace($text, '(\r?\n)?[^\r\n]*' + [regex]::Escape($marker), '')
            foreach ($line in $lines) { $new += "`r`n$line $marker" }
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

function New-TitleCertificate {
    $certificate = New-SelfSignedCertificate -Subject $certificateName -CertStoreLocation Cert:\LocalMachine\My `
        -NotAfter (Get-Date).AddMinutes($Minutes + 60) -KeyExportPolicy NonExportable -KeyUsage DigitalSignature, KeyEncipherment `
        -TextExtension "2.5.29.17={text}DNS=$titleHost", '2.5.29.37={text}1.3.6.1.5.5.7.3.1', '2.5.29.19={text}CA=false'
    $trusted = New-Object Security.Cryptography.X509Certificates.X509Store 'Root', 'LocalMachine'
    $trusted.Open('ReadWrite')
    # the public part only
    $trusted.Add((New-Object Security.Cryptography.X509Certificates.X509Certificate2 @(, $certificate.RawData)))
    $trusted.Close()
    return $certificate
}

function Remove-Fix {
    Set-HostsLines @()
    foreach ($store in 'Root', 'My') {
        Get-ChildItem "Cert:\LocalMachine\$store" | Where-Object Subject -eq $certificateName | ForEach-Object {
            if ($_.HasPrivateKey) { Remove-Item $_.PSPath -DeleteKey } else { Remove-Item $_.PSPath }
        }
    }
    Remove-ItemProperty -Path $runOnce -Name 'FlarialXboxSignInFix' -ErrorAction SilentlyContinue
    Remove-Item $cleanupFolder -Recurse -Force -ErrorAction SilentlyContinue
}

# Keeps the window open long enough to read why the script stopped.
function Exit-WithMessage([string]$message) {
    Write-Host $message
    Read-Host 'Press Enter to close' | Out-Null
    exit 1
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
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public class XboxRelay : IDisposable
{
    const int StaggerMs = 700;
    readonly TcpListener listener;
    readonly string[] servers;
    readonly int rounds;
    readonly X509Certificate2 certificate;
    readonly byte[] savedList, savedGameList;
    public int Connected, Unanswered, AnsweredLocally;

    public XboxRelay(string address, string[] servers, int rounds, X509Certificate2 certificate, string savedList, string savedGameList)
    {
        this.servers = servers;
        this.rounds = rounds;
        this.certificate = certificate;
        this.savedList = Encoding.UTF8.GetBytes(savedList);
        this.savedGameList = Encoding.UTF8.GetBytes(savedGameList);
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
                if (answer == null && certificate != null) { await AnswerLocally(local, hello); return; }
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

    // Finishes the connection here and sends a saved list, or an error for anything else that was asked for.
    async Task AnswerLocally(NetworkStream local, byte[] hello)
    {
        using (var secure = new SslStream(new Replay(hello, local)))
        {
            await secure.AuthenticateAsServerAsync(certificate, false, SslProtocols.Tls12, false);
            var reader = new StreamReader(secure);
            var request = await reader.ReadLineAsync();
            while (!string.IsNullOrEmpty(await reader.ReadLineAsync())) { }
            byte[] body = null;
            if (request != null && request.StartsWith("GET /titles/default/endpoints")) body = savedList;
            if (request != null && request.StartsWith("GET /titles/current/endpoints")) body = savedGameList;
            var known = body != null;
            body = body ?? new byte[0];
            var head = Encoding.ASCII.GetBytes("HTTP/1.1 " + (known ? "200 OK" : "503 Service Unavailable") +
                "\r\nContent-Type: application/json\r\nContent-Length: " + body.Length + "\r\nConnection: close\r\n\r\n");
            await secure.WriteAsync(head, 0, head.Length);
            await secure.WriteAsync(body, 0, body.Length);
            if (known) Interlocked.Increment(ref AnsweredLocally); else Interlocked.Increment(ref Unanswered);
        }
    }

    // The connection, with the TLS hello that was already read put back in front.
    class Replay : Stream
    {
        readonly byte[] first;
        readonly NetworkStream rest;
        int position;
        public Replay(byte[] first, NetworkStream rest) { this.first = first; this.rest = rest; }
        public override int Read(byte[] buffer, int offset, int count)
        {
            if (position == first.Length) return rest.Read(buffer, offset, count);
            count = Math.Min(count, first.Length - position);
            Buffer.BlockCopy(first, position, buffer, offset, count);
            position += count;
            return count;
        }
        public override void Write(byte[] buffer, int offset, int count) { rest.Write(buffer, offset, count); }
        public override void Flush() { }
        public override bool CanRead { get { return true; } }
        public override bool CanWrite { get { return true; } }
        public override bool CanSeek { get { return false; } }
        public override long Length { get { throw new NotSupportedException(); } }
        public override long Position { get { throw new NotSupportedException(); } set { throw new NotSupportedException(); } }
        public override long Seek(long offset, SeekOrigin origin) { throw new NotSupportedException(); }
        public override void SetLength(long value) { throw new NotSupportedException(); }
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
        while (answer == null && (started < order.Length * rounds || running.Count > 0))
        {
            if (started < order.Length * rounds && next.IsCompleted)
            {
                var server = new TcpClient();
                clients.Add(server);
                running.Add(Ask(server, order[started++ % order.Length], hello));
                next = Task.Delay(StaggerMs);
            }
            IEnumerable<Task> waiting = running;
            if (started < order.Length * rounds) waiting = waiting.Concat(new[] { next });
            var attempt = await Task.WhenAny(waiting) as Task<Answer>;
            if (attempt == null) continue;
            running.Remove(attempt);
            answer = attempt.Result;
        }
        foreach (var client in clients) if (answer == null || client != answer.Server) client.Close();
        return answer;
    }

    async Task<Answer> Ask(TcpClient server, string address, byte[] hello)
    {
        var reply = Reply(server, address, hello);
        if (await Task.WhenAny(reply, Task.Delay(certificate == null ? 8000 : 2500)) != reply) { server.Close(); return null; }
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

# Microsoft's answer to https://title.mgt.xboxlive.com/titles/default/endpoints?type=1 on 22 December 2026
$savedList = @'
{"EndPoints":[
{"Protocol":"https","Host":"musicdelivery-ssl.xboxlive.com","HostType":"fqdn","RelyingParty":"http://music.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"cloudcollection-ssl.xboxlive.com","HostType":"fqdn","RelyingParty":"http://music.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"websockets.platform.bing.com","HostType":"fqdn","RelyingParty":"http://platform.bing.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"websockets.platform.bing-int.com","HostType":"fqdn","RelyingParty":"http://platform.bing.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"inventory.xboxlive.com","HostType":"fqdn","RelyingParty":"http://licensing.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"licensing.xboxlive.com","HostType":"fqdn","RelyingParty":"http://licensing.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"accountstroubleshooter.xboxlive.com","HostType":"fqdn","RelyingParty":"http://accounts.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"gamertag.xboxlive.com","HostType":"fqdn","RelyingParty":"http://accounts.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"help.ui.xboxlive.com","HostType":"fqdn","RelyingParty":"http://uxservices.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.ui.xboxlive.com","HostType":"wildcard"},
{"Protocol":"https","Host":"data-vef.xboxlive.com","HostType":"fqdn","RelyingParty":"http://data-vef.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"update.xboxlive.com","HostType":"fqdn","RelyingParty":"http://update.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"updatepc.xboxlive.com","HostType":"fqdn","RelyingParty":"http://update.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"update-cdn.xboxlive.com","HostType":"fqdn","RelyingParty":"http://update.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"packages.xboxlive.com","HostType":"fqdn","RelyingParty":"http://update.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"packagespc.xboxlive.com","HostType":"fqdn","RelyingParty":"http://update.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"instance.mgt.xboxlive.com","HostType":"fqdn","RelyingParty":"http://instance.mgt.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":2},
{"Protocol":"https","Host":"device.mgt.xboxlive.com","HostType":"fqdn","RelyingParty":"http://device.mgt.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"device.mgt.xboxlive.com","HostType":"fqdn","Path":"/registrations/bestv","RelyingParty":"http://bestv.device.mgt.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"device.mgt.xboxlive.com","HostType":"fqdn","Path":"/devices/current/unlock","RelyingParty":"http://unlock.device.mgt.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"xkms.xboxlive.com","HostType":"fqdn","RelyingParty":"http://xkms.xboxlive.com","TokenType":"JWT","MinTlsVersion":"1.2","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"privileges.xboxlive.com","HostType":"fqdn","RelyingParty":"http://banning.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"privileges.xboxlive.com","HostType":"fqdn","Path":"/upsell","RelyingParty":"http://xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"settings.xboxlive.com","HostType":"fqdn","RelyingParty":"http://xboxlive.com","TokenType":"JWT","ServerCertIndex":[0,1],"SignaturePolicyIndex":1},
{"Protocol":"https","Host":"*.experimentation.xboxlive.com","HostType":"wildcard","RelyingParty":"http://experimentation.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"*.xboxlive.com","HostType":"wildcard","RelyingParty":"http://xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.xbox.com","HostType":"wildcard","RelyingParty":"rp://amsshop-stage2.xbox.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"xboxdesignlab.xbox.com","HostType":"fqdn","RelyingParty":"rp://xboxdesignlab.xbox.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"xboxlive.com","HostType":"fqdn","RelyingParty":"http://xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"http","Host":"*.xboxlive.com","HostType":"wildcard"},
{"Protocol":"https","Host":"xaaa.bbtv.cn","HostType":"fqdn","Path":"/xboxsms/OOBEService/AuthorizationStatus","RelyingParty":"http://bestvrp.bestv.com/","SubRelyingParty":"http://www.bestv.com.cn/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.data.microsoft.com","HostType":"wildcard","RelyingParty":"http://vortex.microsoft.com","TokenType":"JWT"},
{"Protocol":"https","Host":"*.vortex-win-sandbox.data.microsoft.com","HostType":"wildcard","RelyingParty":"http://vortex-sbx.microsoft.com","TokenType":"JWT"},
{"Protocol":"https","Host":"*.vortex-sandbox.data.microsoft.com","HostType":"wildcard","RelyingParty":"http://vortex-sbx.microsoft.com","TokenType":"JWT"},
{"Protocol":"https","Host":"vortex-events.xboxlive.com","HostType":"fqdn","RelyingParty":"http://events.xboxlive.com","TokenType":"JWT"},
{"Protocol":"https","Host":"*.pipe.int.trafficmanager.net","HostType":"wildcard","RelyingParty":"http://vortex-sbx.microsoft.com","TokenType":"JWT"},
{"Protocol":"https","Host":"*.events-sandbox.data.microsoft.com","HostType":"wildcard","RelyingParty":"http://vortex-sbx.microsoft.com","TokenType":"JWT"},
{"Protocol":"https","Host":"musicimage.xboxlive.com","HostType":"fqdn"},
{"Protocol":"https","Host":"*.xboxservices.com","HostType":"wildcard","RelyingParty":"http://mp.microsoft.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"assets.xboxservices.com","HostType":"fqdn"},
{"Protocol":"https","Host":"*.mp.microsoft.com","HostType":"wildcard","RelyingParty":"http://mp.microsoft.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"account.microsoft.com","HostType":"fqdn","RelyingParty":"http://mp.microsoft.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.account.microsoft.com","HostType":"wildcard","RelyingParty":"http://mp.microsoft.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"licensing.mp.microsoft.com","HostType":"fqdn","RelyingParty":"http://licensing.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.licensing.commerce.microsoft.com","HostType":"wildcard","RelyingParty":"http://licensing.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"collections.mp.microsoft.com","HostType":"fqdn","RelyingParty":"http://licensing.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"api.twitch.tv","HostType":"fqdn","RelyingParty":"https://twitchxboxrp.twitch.tv/","TokenType":"JWT"},
{"Protocol":"https","Host":"xdes.xboxlive.com","HostType":"fqdn","RelyingParty":"http://xdes.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.gameservices.xboxlive.com","HostType":"wildcard","RelyingParty":"https://gameservices.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"ssl.bing.com","HostType":"fqdn","Path":"/speechreco/xbox/accessibility","RelyingParty":"http://platform.bing.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"speech.bing.com","HostType":"fqdn","RelyingParty":"http://platform.bing.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"zto.dds.microsoft.com","HostType":"fqdn","RelyingParty":"http://dds.microsoft.com","TokenType":"JWT"},
{"Protocol":"https","Host":"user.mgt.xboxlive.com","HostType":"fqdn","RelyingParty":"http://accounts.xboxlive.com","TokenType":"JWT"},
{"Protocol":"https","Host":"gssv-auth-prod.xboxlive.com","HostType":"fqdn","RelyingParty":"http://gssv.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"gssv-auth-strs.xboxlive.com","HostType":"fqdn","RelyingParty":"http://gssv.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.gssv-play-prod.xboxlive.com","HostType":"wildcard","RelyingParty":"http://gssv.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"gssv-play-prod.xboxlive.com","HostType":"fqdn","RelyingParty":"http://gssv.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.gssv-play-test.xboxlive.com","HostType":"wildcard","RelyingParty":"http://gssv.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"gssv-play-test.xboxlive.com","HostType":"fqdn","RelyingParty":"http://gssv.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.gssv-play-int.xboxlive.com","HostType":"wildcard","RelyingParty":"http://gssv.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"gssv-play-int.xboxlive.com","HostType":"fqdn","RelyingParty":"http://gssv.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.gssv-play-prod.xboxlive.com","HostType":"wildcard","Path":"/v5/sessions/cloud","RelyingParty":"http://connect.gssv.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.gssv-play-test.xboxlive.com","HostType":"wildcard","Path":"/v5/sessions/cloud","RelyingParty":"http://connect.gssv.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.gssv-play-int.xboxlive.com","HostType":"wildcard","Path":"/v5/sessions/cloud","RelyingParty":"http://connect.gssv.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"settings-sandbox.data.microsoft.com","HostType":"fqdn","RelyingParty":"http://onesettings-xbox-rp.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"settings-win.data.microsoft.com","HostType":"fqdn","RelyingParty":"http://onesettings-xbox-rp.com/","TokenType":"JWT","ServerCertIndex":[2]},
{"Protocol":"https","Host":"settings-ppe.data.microsoft.com","HostType":"fqdn","RelyingParty":"http://onesettings-xbox-rp.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"settings.data.microsoft.com","HostType":"fqdn","RelyingParty":"http://onesettings-xbox-rp.com/","TokenType":"JWT","ServerCertIndex":[3,0]},
{"Protocol":"https","Host":"playfabapi.com","HostType":"fqdn","RelyingParty":"http://playfab.xboxlive.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"sisu.xboxlive.com","HostType":"fqdn","RelyingParty":"http://sisu.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"beta-sisu.xboxlive.com","HostType":"fqdn","RelyingParty":"http://sisu.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":1},
{"Protocol":"https","Host":"*.gamepass.com","HostType":"wildcard","RelyingParty":"http://xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"gamepassperks.xboxservices.com","HostType":"fqdn","RelyingParty":"http://xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"gamepassperks-staging.xboxservices.com","HostType":"fqdn","RelyingParty":"http://xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"xflight.xboxlive.com","HostType":"fqdn","RelyingParty":"http://xflight.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"xrap.xboxlive.com","HostType":"fqdn","RelyingParty":"rp://rap.xboxflight.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"rap-fd.xboxlive.com","HostType":"fqdn","RelyingParty":"rp://rap.xboxflight.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"streaming.xboxlive.com","HostType":"fqdn","RelyingParty":"rp://streaming.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.support.xboxlive.com","HostType":"wildcard","RelyingParty":"rp://support.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"streaming-ppe.xboxlive.com","HostType":"fqdn","RelyingParty":"rp://streaming.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"xoobe.xboxlive.com","HostType":"fqdn","RelyingParty":"rp://xoobe.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"xoobe.platform.xboxservices.com","HostType":"fqdn","RelyingParty":"rp://xoobe.xboxlive.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.ide.platform.xboxservices.com","HostType":"wildcard","RelyingParty":"rp://ide.platform.xboxservices.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.ppe.exp.xboxservices.com","HostType":"wildcard","RelyingParty":"rp://ppe.exp.xboxservices.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.exp.xboxservices.com","HostType":"wildcard","RelyingParty":"rp://exp.xboxservices.com/","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"contentaccess.exp.xboxservices.com","HostType":"fqdn","RelyingParty":"http://mp.microsoft.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"gamingconsent-staging.xboxlive.com","HostType":"fqdn","RelyingParty":"http://gamingconsent.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"gamingconsent.xboxlive.com","HostType":"fqdn","RelyingParty":"http://gamingconsent.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"*.sucu.xboxlive.com","HostType":"wildcard","RelyingParty":"http://update.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0},
{"Protocol":"https","Host":"xgrant.xboxlive.com","HostType":"fqdn","RelyingParty":"rp://rewards.xboxlive.com","TokenType":"JWT","SignaturePolicyIndex":0}
],
"SignaturePolicies":[{"Version":1,"SupportedAlgorithms":["ES256"],"MaxBodyBytes":8192,"SupportedSignatureTypes":["XBL"]},{"Version":1,"SupportedAlgorithms":["ES256"],"MaxBodyBytes":2147483647,"SupportedSignatureTypes":["XBL"]},{"Version":2,"SupportedAlgorithms":["ES256"],"MaxBodyBytes":0,"SupportedSignatureTypes":["DPoP","XBL"]}],
"Certs":[{"Thumbprint":"54D9D20239080C32316ED9FF980A48988F4ADF2D","IsIssuer":true,"RootCertIndex":0},{"Thumbprint":"D5A9ACDB80066D0E67FF65A939BBBC952F8ED171","RootCertIndex":0},{"Thumbprint":"8F43288AD272F3103B6FB1428485EA3014C0BCFE","IsIssuer":true,"RootCertIndex":1},{"Thumbprint":"AD898AC73DF333EB60AC1F5FC6C4B2219DDB79B7","IsIssuer":true,"RootCertIndex":0}],
"RootCerts":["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"]}
'@

# Microsoft's answer to https://title.mgt.xboxlive.com/titles/current/endpoints for Minecraft on 23 December 2026.
# The request doesn't show which app is asking, so every app gets this list. The Xbox app signs in with it too.
$savedGameList = @'
{"EndPoints":[
{"Protocol":"https","Host":"payments.realms.minecraft.net","HostType":"fqdn","RelyingParty":"https://payments.realms.minecraft.net/","TokenType":"JWT"},
{"Protocol":"https","Host":"payments-dev.realms.minecraft.net","HostType":"fqdn","RelyingParty":"https://payments-dev.realms.minecraft.net/","TokenType":"JWT"},
{"Protocol":"https","Host":"payments-stage.realms.minecraft.net","HostType":"fqdn","RelyingParty":"https://payments-stage.realms.minecraft.net/","TokenType":"JWT"},
{"Protocol":"https","Host":"minecraft-int-wallet.commerce.gameservices.com","HostType":"fqdn","RelyingParty":"https://minecraft.commerce.microsoftstudios.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"minecraft-wallet.commerce.gameservices.com","HostType":"fqdn","RelyingParty":"https://minecraft.commerce.microsoftstudios.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.api.projectdenali.microsoft.com","HostType":"wildcard","RelyingParty":"https://minecraft.remix3d.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.remix3d.com","HostType":"wildcard","RelyingParty":"https://minecraft.remix3d.com/","TokenType":"JWT"},
{"Protocol":"https","Host":"pocket.realms.minecraft.net","HostType":"fqdn","RelyingParty":"https://pocket.realms.minecraft.net/","TokenType":"JWT"},
{"Protocol":"https","Host":"pocket-dev.realms.minecraft.net","HostType":"fqdn","RelyingParty":"https://pocket-dev.realms.minecraft.net/","TokenType":"JWT"},
{"Protocol":"https","Host":"pocket-stage.realms.minecraft.net","HostType":"fqdn","RelyingParty":"https://pocket-stage.realms.minecraft.net/","TokenType":"JWT"},
{"Protocol":"https","Host":"multiplayer.minecraft.net","HostType":"fqdn","RelyingParty":"https://multiplayer.minecraft.net/","TokenType":"JWT"},
{"Protocol":"https","Host":"multiplayer.mojang.zone","HostType":"fqdn","RelyingParty":"https://multiplayer.mojang.zone/","TokenType":"JWT"},
{"Protocol":"https","Host":"*.playfabapi.com","HostType":"wildcard","RelyingParty":"https://b980a380.minecraft.playfabapi.com/","TokenType":"JWT"},
{"Protocol":"http","Host":"*","HostType":"wildcard"},
{"Protocol":"https","Host":"*","HostType":"wildcard"}
]}
'@

function Test-Enter {
    try { while ([Console]::KeyAvailable) { if ([Console]::ReadKey($true).Key -eq 'Enter') { return $true } } }
    catch [InvalidOperationException] { } # no keyboard attached
    return $false
}

$onlyCopy = New-Object Threading.Mutex($false, 'Global\FlarialXboxSignInFix')
$first = $false
try { $first = $onlyCopy.WaitOne(0) }
catch [Threading.AbandonedMutexException] { $first = $true } # the last copy was closed
if (-not $first) { Exit-WithMessage 'The Xbox sign-in fix is already running in another window.' }

Remove-Fix
$ownEntry = "(?im)^[ \t]*[0-9a-f:.]+[ \t][^#\r\n]*($([regex]::Escape($deviceHost))|$([regex]::Escape($titleHost)))"
if ($bytesAsText.GetString([IO.File]::ReadAllBytes($hostsFile)) -match $ownEntry) {
    Exit-WithMessage "Your hosts file already has its own entry for $deviceHost or $titleHost. Remove it and run this again."
}

New-Item $cleanupFolder -ItemType Directory -Force | Out-Null
Copy-Item $PSCommandPath $cleanupScript -Force
$command = "`"$powerShell`" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$cleanupScript`""
New-ItemProperty -Path $runOnce -Name 'FlarialXboxSignInFix' -Value "$command -RemoveOnly" -Force | Out-Null
Start-Process $powerShell -WindowStyle Hidden -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$cleanupScript`" -RemoveAfterProcess $PID"

$device = $title = $problem = $null
try {
    $device = New-Object XboxRelay($deviceRelay, $deviceServers, 3, $null, '', '')
    $title = New-Object XboxRelay($titleRelay, $titleServers, 1, (New-TitleCertificate), $savedList, $savedGameList)
    Set-HostsLines "$deviceRelay $deviceHost", "$titleRelay $titleHost"
    Write-Host 'Ready. Keep this window open, then open Minecraft and sign in.'
    Write-Host 'If sign-in fails, try it again: some attempts still fail while the servers are overloaded.'
    Write-Host 'Press Enter here once you are signed in.'
    $connected = $unanswered = $saved = 0
    $end = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $end -and -not (Test-Enter)) {
        Start-Sleep -Milliseconds 200
        if ($title.AnsweredLocally -gt 0 -and $saved -eq 0) {
            $saved = 1
            Write-Host "$(Get-Date -Format T)  Microsoft's service list is down. Using the saved copy."
        }
        if ($device.Connected -ne $connected) {
            $connected = $device.Connected
            Write-Host "$(Get-Date -Format T)  Reached an Xbox sign-in server."
        }
        if ($device.Unanswered -ne $unanswered) {
            $unanswered = $device.Unanswered
            Write-Host "$(Get-Date -Format T)  No Xbox sign-in server answered. Try signing in again."
        }
    }
}
catch { $problem = $_ }
finally {
    Remove-Fix
    foreach ($relay in $device, $title) { if ($relay) { $relay.Dispose() } }
    Write-Host 'Done. Windows is using its normal Xbox servers again.'
}
if ($problem) { Exit-WithMessage "Something went wrong: $problem" }
