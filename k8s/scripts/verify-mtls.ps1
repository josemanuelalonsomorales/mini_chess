#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$kube = @('--context', 'docker-desktop', '-n', 'mini-chess')
$mode = kubectl @kube get peerauthentication default -o 'jsonpath={.spec.mtls.mode}'
if ($mode -ne 'STRICT') { throw 'Se esperaba PeerAuthentication STRICT.' }

$run = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$created = @()
$grpcProbe = 'printf "\000\000\000\000\002\010\001" | curl -fsS --http2-prior-knowledge --connect-timeout 3 --max-time 8 -D - -o /dev/null -H Content-Type:application/grpc -H "TE: trailers" --data-binary @- http://game-service:50053/pb.GameService/GetGameState'
try {
    foreach ($client in @('mesh', 'plain')) {
        $pod = "verify-mtls-$client-$run"
        $inject = if ($client -eq 'mesh') { 'true' } else { 'false' }
        @{
            apiVersion = 'v1'
            kind = 'Pod'
            metadata = @{ name = $pod; labels = @{ 'sidecar.istio.io/inject' = $inject } }
            spec = @{
                restartPolicy = 'Never'
                automountServiceAccountToken = $false
                activeDeadlineSeconds = 180
                containers = @(@{ name = 'curl'; image = 'curlimages/curl:8.16.0'; command = @('sleep', '180') })
            }
        } | ConvertTo-Json -Depth 9 -Compress | kubectl @kube create -f -
        $created += $pod
        kubectl @kube wait --for=condition=Ready "pod/$pod" --timeout=90s

        $spec = kubectl @kube get pod $pod -o json | ConvertFrom-Json
        $containers = @($spec.spec.containers) + @($spec.spec.initContainers)
        if (('istio-proxy' -in $containers.name) -ne ($client -eq 'mesh')) {
            throw "El estado del sidecar es inesperado para $pod."
        }

        $PSNativeCommandUseErrorActionPreference = $false
        try {
            $http = kubectl @kube exec $pod -c curl -- curl -fsS --connect-timeout 3 --max-time 8 http://nginx-gateway:8000/heartbeat 2>&1
            $httpCode = $LASTEXITCODE
            $grpc = kubectl @kube exec $pod -c curl -- sh -ec $grpcProbe 2>&1
            $grpcCode = $LASTEXITCODE
        }
        finally { $PSNativeCommandUseErrorActionPreference = $true }

        if ($client -eq 'mesh') {
            if ($httpCode -ne 0 -or $http -ne 'OK' -or $grpcCode -ne 0 -or -not ($grpc -match '^grpc-status: 0\s*$')) {
                throw "Falló el cliente con sidecar. HTTP=$httpCode, gRPC=$grpcCode."
            }
            Write-Output 'Cliente con sidecar: heartbeat OK y grpc-status 0.'
        } else {
            if ($httpCode -ne 56 -or $grpcCode -ne 56) {
                throw "Se esperaban dos rechazos por reset. HTTP=$httpCode, gRPC=$grpcCode."
            }
            Write-Output 'Cliente sin sidecar: conexiones HTTP y gRPC rechazadas por reset.'
        }
    }
}
finally {
    if ($created.Count) { kubectl @kube delete pod $created --ignore-not-found --wait=false }
}
