#requires -Version 5.1
param(
    [Parameter(Mandatory = $true)][string]$RootDir,
    [Parameter(Mandatory = $true)][int]$Port
)

$ErrorActionPreference = 'Stop'
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
try {
    $listener.Start()
    $statePath = Join-Path $RootDir 'state\pac-server.json'
    $state = [pscustomobject]@{ pid = $PID; port = $Port; startedAt = (Get-Date).ToString('o') }
    [IO.File]::WriteAllText($statePath, ($state | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
    $pacPath = Join-Path $RootDir 'state\aiguard.pac'

    while ($true) {
        $client = $listener.AcceptTcpClient()
        try {
            $client.ReceiveTimeout = 5000
            $client.SendTimeout = 5000
            $stream = $client.GetStream()
            $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::ASCII, $false, 1024, $true)
            $request = $reader.ReadLine()
            while ($true) {
                $line = $reader.ReadLine()
                if ([string]::IsNullOrEmpty($line)) { break }
            }
            if ($request -match '^GET\s+/proxy\.pac(?:\?\S*)?\s+HTTP/') {
                $body = [IO.File]::ReadAllBytes($pacPath)
                $contentType = 'application/x-ns-proxy-autoconfig; charset=utf-8'
                $status = '200 OK'
            } elseif ($request -match '^GET\s+/health\s+HTTP/') {
                $body = [Text.Encoding]::UTF8.GetBytes('ok')
                $contentType = 'text/plain; charset=utf-8'
                $status = '200 OK'
            } else {
                $body = [Text.Encoding]::UTF8.GetBytes('not found')
                $contentType = 'text/plain; charset=utf-8'
                $status = '404 Not Found'
            }
            $headers = "HTTP/1.1 $status`r`nContent-Type: $contentType`r`nContent-Length: $($body.Length)`r`nCache-Control: no-cache`r`nConnection: close`r`nX-Content-Type-Options: nosniff`r`n`r`n"
            $headerBytes = [Text.Encoding]::ASCII.GetBytes($headers)
            $stream.Write($headerBytes, 0, $headerBytes.Length)
            $stream.Write($body, 0, $body.Length)
            $stream.Flush()
        } catch {
        } finally {
            $client.Close()
        }
    }
} finally {
    $listener.Stop()
}
