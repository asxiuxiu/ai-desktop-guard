#requires -Version 5.1
# 本机固定端口代理转发器：监听固定的回环端口，把连接转给当前健康上游代理，
# 上游不可用时自动逐连接回落直连。这样用户级代理环境变量不绑定 Veee/Clash 端口，
# 已经启动的进程（如 Kimi Code）在代理切换、失效或开机无代理时仍能继续联网。

$script:FailoverRelaySource = @'
using System;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public sealed class AIGuardFailoverRelay : IDisposable
{
    private readonly int _port;
    private readonly string _statePath;
    private TcpListener _listener;
    private Thread _acceptThread;
    private volatile bool _stopping;
    private long _upstreamBlockedUntilTicks;
    private long _totalConnections;
    private long _upstreamConnections;
    private long _directConnections;
    private long _directFallbacks;
    private int _activeClients;

    public AIGuardFailoverRelay(int port, string statePath)
    {
        _port = port;
        _statePath = statePath;
    }

    public int Port { get { return _port; } }
    public int ActiveClients { get { return _activeClients; } }
    public long TotalConnections { get { return Interlocked.Read(ref _totalConnections); } }
    public long UpstreamConnections { get { return Interlocked.Read(ref _upstreamConnections); } }
    public long DirectConnections { get { return Interlocked.Read(ref _directConnections); } }
    public long DirectFallbacks { get { return Interlocked.Read(ref _directFallbacks); } }

    public void Start()
    {
        if (_listener != null) { return; }
        _stopping = false;
        _listener = new TcpListener(IPAddress.Loopback, _port);
        _listener.Start(256);
        _acceptThread = new Thread(AcceptLoop);
        _acceptThread.IsBackground = true;
        _acceptThread.Name = "AIGuardRelayAccept";
        _acceptThread.Start();
    }

    public void Stop()
    {
        _stopping = true;
        try { if (_listener != null) { _listener.Stop(); } } catch { }
        _listener = null;
    }

    public void Dispose()
    {
        Stop();
    }

    private void AcceptLoop()
    {
        while (!_stopping)
        {
            try
            {
                TcpClient client = _listener.AcceptTcpClient();
                Interlocked.Increment(ref _totalConnections);
                Interlocked.Increment(ref _activeClients);
                ThreadPool.QueueUserWorkItem(HandleClient, client);
            }
            catch (ObjectDisposedException) { break; }
            catch (SocketException) { if (_stopping) { break; } Thread.Sleep(20); }
            catch (Exception) { if (_stopping) { break; } Thread.Sleep(50); }
        }
    }

    private void HandleClient(object state)
    {
        TcpClient client = (TcpClient)state;
        try
        {
            client.NoDelay = true;
            client.ReceiveTimeout = 15000;
            client.SendTimeout = 15000;
            NetworkStream clientStream = client.GetStream();
            byte[] headerBytes = ReadHeader(clientStream, 65536);
            if (headerBytes == null || headerBytes.Length == 0) { return; }
            string headerText = Encoding.ASCII.GetString(headerBytes);
            int firstEnd = headerText.IndexOf("\r\n", StringComparison.Ordinal);
            string firstLine = firstEnd >= 0 ? headerText.Substring(0, firstEnd) : headerText;
            string[] parts = firstLine.Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length < 2) { return; }
            // 头部读取完成后取消握手阶段的 15 秒超时：SSE/WebSocket 等长连接可能长时间无上行数据。
            client.ReceiveTimeout = 0;
            client.SendTimeout = 0;
            string method = parts[0].ToUpperInvariant();
            string target = parts[1];
            if (method == "CONNECT")
            {
                HandleConnect(clientStream, target, GetBytesAfterHeader(headerBytes));
            }
            else
            {
                HandleHttp(clientStream, headerBytes, target);
            }
        }
        catch { }
        finally
        {
            try { client.Close(); } catch { }
            Interlocked.Decrement(ref _activeClients);
        }
    }

    private string GetUpstreamHostPort()
    {
        try
        {
            if (DateTime.UtcNow.Ticks < Interlocked.Read(ref _upstreamBlockedUntilTicks)) { return null; }
            if (String.IsNullOrEmpty(_statePath) || !File.Exists(_statePath)) { return null; }
            string text;
            using (FileStream fs = new FileStream(_statePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
            using (StreamReader sr = new StreamReader(fs, Encoding.UTF8, true))
            {
                text = sr.ReadToEnd();
            }
            string mode = ExtractJsonString(text, "mode");
            if (!String.Equals(mode, "proxy", StringComparison.OrdinalIgnoreCase)) { return null; }
            string active = ExtractJsonString(text, "activeUrl");
            if (String.IsNullOrEmpty(active)) { return null; }
            Uri uri = new Uri(active);
            if (!String.Equals(uri.Scheme, "http", StringComparison.OrdinalIgnoreCase)) { return null; }
            if (!String.Equals(uri.Host, "127.0.0.1", StringComparison.OrdinalIgnoreCase)) { return null; }
            if (uri.Port <= 0 || uri.Port == _port) { return null; }
            return uri.Host + ":" + uri.Port.ToString(CultureInfo.InvariantCulture);
        }
        catch { return null; }
    }

    private static string ExtractJsonString(string json, string key)
    {
        if (String.IsNullOrEmpty(json) || String.IsNullOrEmpty(key)) { return ""; }
        Match match = Regex.Match(json, "\"" + Regex.Escape(key) + "\"\\s*:\\s*\"([^\"]*)\"");
        return match.Success ? match.Groups[1].Value : "";
    }

    private static byte[] ReadHeader(NetworkStream stream, int maxBytes)
    {
        MemoryStream buffer = new MemoryStream();
        byte[] chunk = new byte[4096];
        int matched = 0;
        while (buffer.Length < maxBytes)
        {
            int read = stream.Read(chunk, 0, chunk.Length);
            if (read <= 0) { return null; }
            for (int i = 0; i < read; i++)
            {
                byte b = chunk[i];
                buffer.WriteByte(b);
                if (b == 13)
                {
                    if (matched == 0 || matched == 2) { matched = matched + 1; }
                    else if (matched == 1) { matched = 1; }
                    else { matched = 1; }
                }
                else if (b == 10)
                {
                    if (matched == 1 || matched == 3) { matched = matched + 1; }
                    else { matched = 0; }
                }
                else
                {
                    matched = 0;
                }
                if (matched == 4) { return buffer.ToArray(); }
            }
        }
        return null;
    }

    private static byte[] GetBytesAfterHeader(byte[] data)
    {
        if (data == null) { return null; }
        for (int i = 0; i + 3 < data.Length; i++)
        {
            if (data[i] == 13 && data[i + 1] == 10 && data[i + 2] == 13 && data[i + 3] == 10)
            {
                int start = i + 4;
                int count = data.Length - start;
                if (count <= 0) { return null; }
                byte[] rest = new byte[count];
                Buffer.BlockCopy(data, start, rest, 0, count);
                return rest;
            }
        }
        return null;
    }

    private void HandleConnect(NetworkStream clientStream, string target, byte[] initialData)
    {
        string host;
        int port;
        if (!ParseHostPort(target, out host, out port))
        {
            SendError(clientStream, "400 Bad Request");
            return;
        }
        string upstream = GetUpstreamHostPort();
        TcpClient remote = null;
        if (!String.IsNullOrEmpty(upstream))
        {
            try
            {
                remote = ConnectProxyTunnel(upstream, target);
                Interlocked.Increment(ref _upstreamConnections);
            }
            catch
            {
                Interlocked.Exchange(ref _upstreamBlockedUntilTicks, DateTime.UtcNow.AddSeconds(8).Ticks);
                Interlocked.Increment(ref _directFallbacks);
                if (remote != null) { try { remote.Close(); } catch { } remote = null; }
            }
        }
        if (remote == null)
        {
            try
            {
                remote = ConnectWithTimeout(host, port, 10000);
                Interlocked.Increment(ref _directConnections);
            }
            catch
            {
                SendError(clientStream, "502 Bad Gateway");
                return;
            }
        }
        try
        {
            byte[] ok = Encoding.ASCII.GetBytes("HTTP/1.1 200 Connection Established\r\nProxy-Agent: AI-Desktop-Guard-Relay\r\n\r\n");
            clientStream.Write(ok, 0, ok.Length);
            clientStream.Flush();
            NetworkStream tunnel = remote.GetStream();
            if (initialData != null && initialData.Length > 0)
            {
                tunnel.Write(initialData, 0, initialData.Length);
                tunnel.Flush();
            }
            RelayBidirectional(clientStream, tunnel);
        }
        catch { }
        finally
        {
            try { remote.Close(); } catch { }
        }
    }

    private void HandleHttp(NetworkStream clientStream, byte[] headerBytes, string target)
    {
        Uri uri;
        if (!Uri.TryCreate(target, UriKind.Absolute, out uri) || !String.Equals(uri.Scheme, "http", StringComparison.OrdinalIgnoreCase))
        {
            SendError(clientStream, "400 Bad Request");
            return;
        }
        string upstream = GetUpstreamHostPort();
        TcpClient remote = null;
        byte[] headerToSend = headerBytes;
        if (!String.IsNullOrEmpty(upstream))
        {
            try
            {
                string upstreamHost;
                int upstreamPort;
                if (!ParseHostPort(upstream, out upstreamHost, out upstreamPort)) { throw new InvalidOperationException("bad upstream"); }
                remote = ConnectWithTimeout(upstreamHost, upstreamPort, 2500);
                Interlocked.Increment(ref _upstreamConnections);
            }
            catch
            {
                Interlocked.Exchange(ref _upstreamBlockedUntilTicks, DateTime.UtcNow.AddSeconds(8).Ticks);
                Interlocked.Increment(ref _directFallbacks);
                if (remote != null) { try { remote.Close(); } catch { } remote = null; }
            }
        }
        if (remote == null)
        {
            try
            {
                remote = ConnectWithTimeout(uri.Host, uri.Port, 10000);
                Interlocked.Increment(ref _directConnections);
            }
            catch
            {
                SendError(clientStream, "502 Bad Gateway");
                return;
            }
            headerToSend = RewriteDirectHttpHeader(headerBytes);
        }
        try
        {
            NetworkStream remoteStream = remote.GetStream();
            remoteStream.Write(headerToSend, 0, headerToSend.Length);
            remoteStream.Flush();
            RelayBidirectional(clientStream, remoteStream);
        }
        catch { }
        finally
        {
            try { remote.Close(); } catch { }
        }
    }

    private static byte[] RewriteDirectHttpHeader(byte[] headerBytes)
    {
        string text = Encoding.ASCII.GetString(headerBytes);
        int firstEnd = text.IndexOf("\r\n", StringComparison.Ordinal);
        if (firstEnd < 0) { return headerBytes; }
        string firstLine = text.Substring(0, firstEnd);
        string rest = text.Substring(firstEnd + 2);
        string[] parts = firstLine.Split(new char[] { ' ' }, StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length < 3) { return headerBytes; }
        Uri uri;
        if (!Uri.TryCreate(parts[1], UriKind.Absolute, out uri)) { return headerBytes; }
        string path = String.IsNullOrEmpty(uri.PathAndQuery) ? "/" : uri.PathAndQuery;
        StringBuilder builder = new StringBuilder();
        builder.Append(parts[0]).Append(' ').Append(path).Append(' ').Append(parts[2]).Append("\r\n");
        string[] lines = rest.Split(new string[] { "\r\n" }, StringSplitOptions.None);
        for (int i = 0; i < lines.Length; i++)
        {
            string line = lines[i];
            if (line.Length == 0) { continue; }
            if (line.StartsWith("Proxy-Connection:", StringComparison.OrdinalIgnoreCase)) { continue; }
            if (line.StartsWith("Proxy-Authorization:", StringComparison.OrdinalIgnoreCase)) { continue; }
            builder.Append(line).Append("\r\n");
        }
        builder.Append("\r\n");
        return Encoding.ASCII.GetBytes(builder.ToString());
    }

    private static TcpClient ConnectProxyTunnel(string upstreamHostPort, string target)
    {
        string host;
        int port;
        if (!ParseHostPort(upstreamHostPort, out host, out port)) { throw new InvalidOperationException("bad upstream address"); }
        TcpClient upstream = ConnectWithTimeout(host, port, 2500);
        try
        {
            NetworkStream stream = upstream.GetStream();
            upstream.ReceiveTimeout = 6000;
            upstream.SendTimeout = 6000;
            byte[] request = Encoding.ASCII.GetBytes("CONNECT " + target + " HTTP/1.1\r\nHost: " + target + "\r\nProxy-Connection: Keep-Alive\r\n\r\n");
            stream.Write(request, 0, request.Length);
            stream.Flush();
            byte[] response = ReadHeader(stream, 16384);
            if (response == null) { throw new IOException("empty upstream response"); }
            string responseText = Encoding.ASCII.GetString(response);
            int lineEnd = responseText.IndexOf("\r\n", StringComparison.Ordinal);
            string statusLine = lineEnd >= 0 ? responseText.Substring(0, lineEnd) : responseText;
            if (statusLine.IndexOf(" 200", StringComparison.Ordinal) < 0)
            {
                throw new IOException("upstream rejected CONNECT: " + statusLine);
            }
            upstream.ReceiveTimeout = 0;
            upstream.SendTimeout = 0;
            return upstream;
        }
        catch
        {
            try { upstream.Close(); } catch { }
            throw;
        }
    }

    private static TcpClient ConnectWithTimeout(string host, int port, int timeoutMs)
    {
        TcpClient client = new TcpClient();
        try
        {
            IAsyncResult result = client.BeginConnect(host, port, null, null);
            if (!result.AsyncWaitHandle.WaitOne(timeoutMs))
            {
                try { client.Close(); } catch { }
                throw new TimeoutException("connect timeout");
            }
            client.EndConnect(result);
            client.NoDelay = true;
            return client;
        }
        catch
        {
            try { client.Close(); } catch { }
            throw;
        }
    }

    private static bool ParseHostPort(string target, out string host, out int port)
    {
        host = "";
        port = 0;
        if (String.IsNullOrEmpty(target)) { return false; }
        string text = target.Trim();
        if (text.StartsWith("["))
        {
            int close = text.IndexOf(']');
            if (close <= 1) { return false; }
            host = text.Substring(1, close - 1);
            if (close + 2 <= text.Length && text[close + 1] == ':')
            {
                Int32.TryParse(text.Substring(close + 2), NumberStyles.Integer, CultureInfo.InvariantCulture, out port);
            }
        }
        else
        {
            int colon = text.LastIndexOf(':');
            if (colon <= 0 || colon >= text.Length - 1) { return false; }
            host = text.Substring(0, colon);
            Int32.TryParse(text.Substring(colon + 1), NumberStyles.Integer, CultureInfo.InvariantCulture, out port);
        }
        return !String.IsNullOrEmpty(host) && port > 0 && port <= 65535;
    }

    private static void RelayBidirectional(NetworkStream clientStream, NetworkStream remoteStream)
    {
        NetworkStream local = clientStream;
        NetworkStream remote = remoteStream;
        Thread up = new Thread(delegate() { CopyStream(remote, local); });
        up.IsBackground = true;
        up.Start();
        CopyStream(local, remote);
        try { up.Join(1000); } catch { }
    }

    private static void CopyStream(Stream from, Stream to)
    {
        try
        {
            byte[] buffer = new byte[32768];
            while (true)
            {
                int read = from.Read(buffer, 0, buffer.Length);
                if (read <= 0) { break; }
                to.Write(buffer, 0, read);
                to.Flush();
            }
        }
        catch { }
        try { to.Close(); } catch { }
    }

    private static void SendError(NetworkStream stream, string status)
    {
        try
        {
            byte[] response = Encoding.ASCII.GetBytes("HTTP/1.1 " + status + "\r\nConnection: close\r\nContent-Length: 0\r\n\r\n");
            stream.Write(response, 0, response.Length);
            stream.Flush();
        }
        catch { }
    }
}
'@

function Get-FailoverRelayPort {
    param($Config = $script:Config)
    $port = 15239
    if ($Config -and $Config.PSObject.Properties['failover'] -and $Config.failover -and $Config.failover.PSObject.Properties['localProxyPort']) {
        $propValue = $Config.failover.localProxyPort
        if ($null -ne $propValue) {
            $parsed = 0
            if ([int]::TryParse([string]$propValue, [ref]$parsed) -and $parsed -gt 0 -and $parsed -le 65535) {
                $port = $parsed
            }
        }
    }
    $pacPort = 0
    if ($Config -and $Config.PSObject.Properties['routing'] -and $Config.routing -and $Config.routing.PSObject.Properties['pacPort']) {
        $pacPort = [int]$Config.routing.pacPort
    }
    if ($pacPort -gt 0 -and $port -eq $pacPort) { $port = 15239 }
    return $port
}

function Get-FailoverRelayUrl {
    param($Config = $script:Config)
    $port = Get-FailoverRelayPort -Config $Config
    if ($port -le 0) { return '' }
    return ('http://127.0.0.1:{0}' -f $port)
}

function Get-FailoverRelayStatePath {
    if (-not $StateDir) { throw 'StateDir 未初始化。' }
    return (Join-Path $StateDir 'local-proxy.json')
}

function Get-FailoverRelayUpstreamStatePath {
    if (-not $StateDir) { throw 'StateDir 未初始化。' }
    return (Join-Path $StateDir 'proxy-failover.json')
}

function Test-FailoverRelayAlive {
    param([int]$Port = 0, [int]$TimeoutMs = 350)
    if ($Port -le 0) { $Port = Get-FailoverRelayPort }
    if ($Port -le 0) { return $false }
    $client = $null
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $ar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne([math]::Max(50, $TimeoutMs))) { return $false }
        $client.EndConnect($ar)
        return $true
    } catch {
        return $false
    } finally {
        if ($client) { try { $client.Close() } catch { } }
    }
}

function Read-FailoverRelayState {
    $path = Get-FailoverRelayStatePath
    if (-not (Test-Path $path)) { return $null }
    try {
        return ([IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json)
    } catch { return $null }
}

function Get-FailoverRelayStatus {
    $port = Get-FailoverRelayPort
    $state = Read-FailoverRelayState
    $alive = Test-FailoverRelayAlive -Port $port
    return [ordered]@{
        url               = (Get-FailoverRelayUrl)
        port              = [int]$port
        alive             = [bool]$alive
        pid               = if ($state) { [int]$state.pid } else { 0 }
        startedAt         = if ($state) { [string]$state.startedAt } else { '' }
        heartbeatAt       = if ($state) { [string]$state.heartbeatAt } else { '' }
        totalConnections  = if ($state) { [long]$state.totalConnections } else { 0 }
        upstreamConnections = if ($state) { [long]$state.upstreamConnections } else { 0 }
        directConnections = if ($state) { [long]$state.directConnections } else { 0 }
        directFallbacks   = if ($state) { [long]$state.directFallbacks } else { 0 }
    }
}

function Ensure-FailoverRelay {
    param([int]$WaitMs = 4000)
    $port = Get-FailoverRelayPort
    if ($port -le 0) { return $false }
    if (Test-FailoverRelayAlive -Port $port -TimeoutMs 250) { return $true }
    $existing = Read-FailoverRelayState
    $starting = $false
    if ($existing -and $existing.pid) {
        try {
            $proc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + [int]$existing.pid) -ErrorAction SilentlyContinue
            if ($proc -and ([string]$proc.CommandLine -match 'launcher\.ps1.*-Action\s+relay')) { $starting = $true }
        } catch { }
    }
    if (-not $starting) {
        $root = if ($ScriptRoot) { $ScriptRoot } else { Split-Path -Parent $PSScriptRoot }
        $launcher = Join-Path $root 'launcher.ps1'
        $argLine = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Action relay -NonInteractive' -f $launcher
        try {
            Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden | Out-Null
        } catch { return $false }
    }
    $deadline = (Get-Date).AddMilliseconds([math]::Max(300, $WaitMs))
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        if (Test-FailoverRelayAlive -Port $port -TimeoutMs 150) { return $true }
    }
    return $false
}

function Stop-FailoverRelayProcess {
    $state = Read-FailoverRelayState
    if ($state -and $state.pid) {
        try {
            $proc = Get-CimInstance Win32_Process -Filter ("ProcessId=" + [int]$state.pid) -ErrorAction SilentlyContinue
            if ($proc -and ([string]$proc.CommandLine -match 'launcher\.ps1.*-Action\s+relay')) {
                Stop-Process -Id ([int]$state.pid) -Force -ErrorAction SilentlyContinue
            }
        } catch { }
    }
    Remove-Item (Get-FailoverRelayStatePath) -Force -ErrorAction SilentlyContinue
}

function Write-FailoverRelayState {
    param($Relay, [string]$StartedAt)
    $payload = [ordered]@{
        pid                   = [int]$PID
        port                  = [int]$Relay.Port
        startedAt             = $StartedAt
        heartbeatAt           = (Get-Date).ToString('o')
        activeClients         = [int]$Relay.ActiveClients
        totalConnections      = [long]$Relay.TotalConnections
        upstreamConnections   = [long]$Relay.UpstreamConnections
        directConnections     = [long]$Relay.DirectConnections
        directFallbacks       = [long]$Relay.DirectFallbacks
    }
    $path = Get-FailoverRelayStatePath
    $tmp = $path + '.tmp'
    $json = $payload | ConvertTo-Json -Depth 4
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
    Move-Item -Path $tmp -Destination $path -Force
}

function Invoke-FailoverRelay {
    $port = Get-FailoverRelayPort
    if ($port -le 0) {
        Write-Host '本地容错转发已禁用。' -ForegroundColor Yellow
        return 1
    }
    $mutex = New-Object System.Threading.Mutex($false, 'Local\AI-Desktop-Guard-FailoverRelay')
    $acquired = $false
    try { $acquired = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) {
        Write-Host '本地容错转发已在运行。' -ForegroundColor Gray
        try { $mutex.Dispose() } catch { }
        return 0
    }
    try {
        if (Test-FailoverRelayAlive -Port $port -TimeoutMs 250) {
            Write-Host ("本地容错转发端口 127.0.0.1:{0} 已被占用，退出。" -f $port) -ForegroundColor Yellow
            return 0
        }
        if (-not ('AIGuardFailoverRelay' -as [type])) {
            Add-Type -TypeDefinition $script:FailoverRelaySource -Language CSharp
        }
        $upstreamStatePath = Get-FailoverRelayUpstreamStatePath
        $relay = New-Object AIGuardFailoverRelay($port, $upstreamStatePath)
        $startedAt = (Get-Date).ToString('o')
        try {
            $relay.Start()
        } catch {
            try { Write-Log 'relay-error' @{ error = $_.Exception.Message; port = $port } } catch { }
            Write-Host ("本地容错转发启动失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
            return 1
        }
        try { Write-Log 'relay-start' @{ pid = [int]$PID; port = $port } } catch { }
        $lastWrite = [datetime]::MinValue
        try {
            while ($true) {
                $now = Get-Date
                if (($now - $lastWrite).TotalMilliseconds -ge 1500) {
                    Write-FailoverRelayState -Relay $relay -StartedAt $startedAt
                    $lastWrite = $now
                }
                Start-Sleep -Milliseconds 500
            }
        } finally {
            try { $relay.Stop() } catch { }
            try {
                $current = Read-FailoverRelayState
                if ($current -and ([int]$current.pid -eq [int]$PID)) { Remove-Item (Get-FailoverRelayStatePath) -Force -ErrorAction SilentlyContinue }
            } catch { }
            try { Write-Log 'relay-stop' @{ pid = [int]$PID; port = $port } } catch { }
        }
    } finally {
        try { $mutex.ReleaseMutex() } catch { }
        try { $mutex.Dispose() } catch { }
    }
    return 0
}
