#Requires -Version 7.4
param([int]$GrafanaPort = 13000, [int]$AppPort = 18110)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$observability = @('--context', 'docker-desktop', '-n', 'observability')
$miniChess = @('--context', 'docker-desktop', '-n', 'mini-chess')
$grafana = "http://127.0.0.1:$GrafanaPort"
$sourcePath = '/api/datasources/proxy/uid/mini-chess-loki/loki/api/v1'
$secret = kubectl @observability get secret grafana -o json | ConvertFrom-Json
$user = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($secret.data.'admin-user'))
$password = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($secret.data.'admin-password'))
$credential = [pscredential]::new($user, (ConvertTo-SecureString $password -AsPlainText -Force))
Remove-Variable secret, password

function Invoke-GrafanaGet([string]$Path) {
    Invoke-RestMethod "$grafana$Path" -Authentication Basic -Credential $credential -AllowUnencryptedAuthentication -TimeoutSec 10
}

function Get-LogStreams([string]$Query, [long]$Start) {
    $encodedQuery = [Uri]::EscapeDataString($Query)
    $reply = Invoke-GrafanaGet "${sourcePath}/query_range?query=$encodedQuery&start=$Start&limit=100"
    if ($reply.status -ne 'success' -or $reply.data.resultType -ne 'streams') {
        throw 'Grafana no devolvió streams de Loki válidos.'
    }
    $reply.data.result
}

$forward = Start-Process kubectl.exe -ArgumentList ($observability + @('port-forward', 'service/grafana', "${GrafanaPort}:80")) -PassThru -WindowStyle Hidden
try {
    $ready = $false
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        if ($forward.HasExited) { throw 'El túnel local de Grafana terminó antes de abrirse.' }
        try {
            $health = Invoke-GrafanaGet '/api/datasources/uid/mini-chess-loki/health'
            if ($health.status -eq 'OK') { $ready = $true; break }
        } catch { Start-Sleep -Seconds 1 }
    }
    if (-not $ready) { throw 'El datasource Loki no está disponible desde Grafana.' }

    $services = @('game-service', 'users-service', 'events-consumer')
    $firstLog = [DateTimeOffset]::UtcNow.AddHours(-72).ToUnixTimeMilliseconds() * 1000000L
    foreach ($service in $services) {
        $pods = kubectl @miniChess get pods -l "app.kubernetes.io/name=$service" -o json | ConvertFrom-Json
        $names = @($pods.items | Where-Object {
            -not $_.metadata.deletionTimestamp -and
            ($_.status.conditions | Where-Object { $_.type -eq 'Ready' -and $_.status -eq 'True' })
        } | ForEach-Object { $_.metadata.name } | Sort-Object)
        if ($names.Count -ne 3) { throw "Se esperaban 3 Pods listos de $service." }
        foreach ($pod in $names) {
            $query = '{namespace="mini-chess",service_name="' + $service + '",pod="' + $pod + '"}'
            $streams = @()
            for ($attempt = 0; $attempt -lt 12; $attempt++) {
                $streams = @(Get-LogStreams $query $firstLog)
                if ($streams.Count) { break }
                Start-Sleep -Seconds 2
            }
            if (-not $streams.Count -or ($streams | Where-Object { $_.stream.pod -ne $pod -or $_.stream.service_name -ne $service })) {
                throw "El filtro de Grafana no devolvió exclusivamente logs de $pod."
            }
            Write-Output "$service | $pod | logs verificados"
        }
    }

    $start = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000L
    pwsh -NoProfile -File (Join-Path $PSScriptRoot 'verify-app.ps1') -Port $AppPort
    $events = @(
        @{ Name = 'user.registered'; Service = 'users-service'; Marker = 'Evento user.registered publicado'; Consumer = 'Usuario registrado procesado' }
        @{ Name = 'game.move_completed'; Service = 'game-service'; Marker = 'Evento game.move_completed publicado'; Consumer = 'Movimiento procesado' }
        @{ Name = 'game.reset'; Service = 'game-service'; Marker = 'Evento game.reset publicado'; Consumer = 'Reinicio procesado' }
    )
    foreach ($event in $events) {
        $producer = '{namespace="mini-chess",service_name="' + $event.Service + '"} |= "' + $event.Marker + '"'
        $consumer = '{namespace="mini-chess",service_name="events-consumer"} |= "' + $event.Consumer + '"'
        for ($attempt = 0; $attempt -lt 20; $attempt++) {
            $published = @(Get-LogStreams $producer $start)
            $processed = @(Get-LogStreams $consumer $start)
            if ($published.Count -and $processed.Count) { break }
            Start-Sleep -Seconds 2
        }
        if (-not $published.Count -or -not $processed.Count) {
            throw "No se observó la publicación y el consumo de $($event.Name)."
        }
        Write-Output "$($event.Name) | $($published[0].stream.pod) -> $($processed[0].stream.pod)"
    }
}
finally {
    if (-not $forward.HasExited) { Stop-Process -Id $forward.Id }
}
