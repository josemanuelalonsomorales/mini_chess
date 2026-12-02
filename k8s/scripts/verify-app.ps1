#Requires -Version 7.4
param([int]$Port = 18000)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$kube = @('--context', 'docker-desktop', '-n', 'mini-chess')
$uri = "http://127.0.0.1:$Port"
function Test-InitialBoard($Game) {
    if ($Game.turno_actual -ne 'WHITE' -or $Game.estado -ne 'IN_PROGRESS' -or @($Game.piezas).Count -ne 20) { return $false }
    $backRank = @('ROOK', 'BISHOP', 'KING', 'BISHOP', 'ROOK')
    $expected = foreach ($index in 0..4) {
        $file = 'ABCDE'[$index]
        "WHITE:$($backRank[$index]):${file}1"
        "WHITE:PAWN:${file}2"
        "BLACK:PAWN:${file}4"
        "BLACK:$($backRank[$index]):${file}5"
    }
    $actual = foreach ($piece in $Game.piezas) {
        "$($piece.jugador):$($piece.tipo):$($piece.pos_x)$($piece.pos_y)"
    }
    return -not (Compare-Object $expected $actual)
}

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

    $page = Invoke-WebRequest "$uri/" -TimeoutSec 5
    if ($page.Content -notmatch '(?i)mini chess') { throw 'No se recibió el frontend de Mini Chess.' }
    $game = Invoke-RestMethod "$uri/api/juego" -TimeoutSec 8
    $pawn = $game.piezas | Where-Object { $_.tipo -eq 'PAWN' -and $_.pos_x -eq 'A' -and $_.pos_y -eq 2 }
    if (-not (Test-InitialBoard $game)) {
        throw 'El tablero debe estar en su posición inicial para probar movimientos.'
    }
    Write-Output 'Frontend, heartbeat y tablero inicial verificados.'

    $username = 'smoke_' + [Guid]::NewGuid().ToString('N').Substring(0, 12)
    $password = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(16))
    $registered = Invoke-RestMethod "$uri/api/usuarios/registro" -Method Post -ContentType 'application/json' -Body (
        @{ username = $username; email = "$username@example.invalid"; password = $password } | ConvertTo-Json
    ) -TimeoutSec 8
    $login = Invoke-RestMethod "$uri/api/usuarios/login" -Method Post -ContentType 'application/json' -Body (
        @{ identifier = $username; password = $password } | ConvertTo-Json
    ) -TimeoutSec 8
    if ($registered.id -ne $login.user.id -or -not $login.access_token) { throw 'Falló la validación del inicio de sesión.' }
    Write-Output "Registro e inicio de sesión verificados. Usuario de prueba: $username."

    $headers = @{ Authorization = "Bearer $($login.access_token)" }
    $move = @{ game_id = $game.id; id_pieza = $pawn.id; destino_x = 'A'; destino_y = 3 }
    $invalid = $move.Clone()
    $invalid.destino_y = 5
    $rejected = Invoke-WebRequest "$uri/api/mover" -Method Post -Headers $headers -ContentType 'application/json' -Body (
        $invalid | ConvertTo-Json
    ) -SkipHttpErrorCheck -TimeoutSec 8
    if ([int]$rejected.StatusCode -ne 400) { throw "El movimiento inválido devolvió HTTP $($rejected.StatusCode)." }
    $null = Invoke-RestMethod "$uri/api/mover" -Method Post -Headers $headers -ContentType 'application/json' -Body (
        $move | ConvertTo-Json
    ) -TimeoutSec 8
    try {
        $after = Invoke-RestMethod "$uri/api/juego" -TimeoutSec 8
        $moved = $after.piezas | Where-Object { $_.id -eq $pawn.id }
        if ($after.turno_actual -ne 'BLACK' -or $moved.pos_x -ne 'A' -or $moved.pos_y -ne 3) {
            throw 'La consulta posterior no refleja el movimiento.'
        }
        Write-Output "Movimiento inválido rechazado y movimiento A2–A3 verificado. Instancia: $($after.instance_id)."
    }
    finally {
        $null = Invoke-RestMethod "$uri/api/reiniciar" -Method Post -Headers $headers -TimeoutSec 8
    }

    $reset = Invoke-RestMethod "$uri/api/juego" -TimeoutSec 8
    if (-not (Test-InitialBoard $reset)) { throw 'Falló la verificación del reinicio.' }
    Write-Output 'Reinicio de la partida verificado.'
}
finally {
    if (-not $forward.HasExited) { Stop-Process -Id $forward.Id }
}
