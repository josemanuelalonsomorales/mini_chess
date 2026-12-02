#Requires -Version 5.1
param([switch]$Comprobar)
# Acceso local a la instalación existente en Docker Desktop.
$ErrorActionPreference = 'Stop'
$kubectl = (Get-Command kubectl.exe -CommandType Application -ErrorAction Stop).Source
$context = 'docker-desktop'
$targets = @(
    @{ Name='Mini Chess'; Namespace='mini-chess'; Service='nginx-gateway'; Port=18800; Remote=8000; Health='/heartbeat' }
    @{ Name='Grafana'; Namespace='observability'; Service='grafana'; Port=18300; Remote=80; Health='/api/health' }
    @{ Name='Jaeger'; Namespace='observability'; Service='jaeger'; Port=18686; Remote=16686; Health='/api/v3/services' }
)
$tunnels = @()
try {
    & $kubectl --context $context wait --for=condition=Ready node/docker-desktop --timeout=120s
    if ($LASTEXITCODE -ne 0) { throw 'Kubernetes no está listo. Comprueba el estado en Docker Desktop.' }
    foreach ($target in $targets) {
        $forwardArgs = @('--context', $context, '-n', $target.Namespace, 'port-forward',
            '--address', '127.0.0.1', "service/$($target.Service)", "$($target.Port):$($target.Remote)")
        $tunnel = Start-Process -FilePath $kubectl -ArgumentList $forwardArgs -PassThru -WindowStyle Hidden
        $tunnels += $tunnel
        $uri = "http://127.0.0.1:$($target.Port)"
        $ready = $false
        for ($attempt=0; $attempt -lt 40; $attempt++) {
            if ($tunnel.HasExited) { throw "Terminó el túnel de $($target.Name). Comprueba el Service y si el puerto $($target.Port) está ocupado." }
            try {
                $request = [Net.HttpWebRequest]::Create($uri + $target.Health)
                $request.Proxy = $null
                $request.Timeout = 3000
                $reply = $request.GetResponse()
                try {
                    if ([int]$reply.StatusCode -eq 200 -and !$tunnel.HasExited) { $ready = $true; break }
                } finally { $reply.Close() }
            } catch { }
            Start-Sleep -Seconds 1
        }
        if (!$ready) { throw "$($target.Name) no respondió en $uri." }
        Write-Host "$($target.Name)   $uri"
    }
    if ($Comprobar) { return }
    Write-Host 'Mantén esta ventana abierta. Ctrl+C cierra los tres túneles locales.'
    while ($true) {
        Start-Sleep -Seconds 2
        foreach ($tunnel in $tunnels) {
            if ($tunnel.HasExited) { throw 'Se cerró un túnel. Vuelve a ejecutar el script para reconectar.' }
        }
    }
} finally {
    foreach ($tunnel in $tunnels) {
        if (!$tunnel.HasExited) { Stop-Process -Id $tunnel.Id }
    }
}
