#Requires -Version 7.4
param([int]$Port = 18000)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$kube = @('--context', 'docker-desktop', '-n', 'mini-chess')
$uri = "http://127.0.0.1:$Port"
$pods = kubectl @kube get pods -l app.kubernetes.io/name=game-service -o json | ConvertFrom-Json
$expected = @($pods.items | Where-Object {
    -not $_.metadata.deletionTimestamp -and
    ($_.status.conditions | Where-Object { $_.type -eq 'Ready' -and $_.status -eq 'True' })
} | ForEach-Object { $_.metadata.name } | Sort-Object)
if ($expected.Count -ne 3) { throw "Se esperaban 3 Pods listos de Game Service. Encontrados: $($expected.Count)." }

$forward = Start-Process kubectl.exe -ArgumentList ($kube + @('port-forward', 'service/nginx-gateway', "${Port}:8000")) -PassThru -WindowStyle Hidden
try {
    $ready = $false
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        if ($forward.HasExited) { throw 'kubectl port-forward terminó antes de abrir el túnel.' }
        try {
            $reply = Invoke-WebRequest "$uri/heartbeat" -TimeoutSec 3
            if ($reply.Content -eq 'OK') { $ready = $true; break }
        } catch { Start-Sleep -Seconds 1 }
    }
    if (-not $ready) { throw 'El heartbeat no respondió a través de Nginx.' }

    $counts = @{}
    foreach ($request in 1..30) {
        $reply = Invoke-WebRequest "$uri/api/juego" -TimeoutSec 8
        $instance = [string]($reply.Headers['X-Instance-Id'] | Select-Object -First 1)
        if ($instance -notin $expected) { throw "X-Instance-Id inesperado en la solicitud ${request}: '$instance'." }
        $body = $reply.Content | ConvertFrom-Json
        if ($body.instance_id -ne $instance) { throw "El encabezado y el cuerpo difieren en la solicitud $request." }
        $counts[$instance]++
    }

    $expected | ForEach-Object {
        [pscustomobject]@{ 'X-Instance-Id' = $_; Solicitudes = [int]$counts[$_] }
    } | Format-Table -AutoSize
    if ($counts.Count -ne $expected.Count) { throw 'Las solicitudes no alcanzaron las tres réplicas.' }
}
finally {
    if (-not $forward.HasExited) { Stop-Process -Id $forward.Id }
}
