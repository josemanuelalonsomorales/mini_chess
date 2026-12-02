#Requires -Version 7.4
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

$context = 'docker-desktop'
$namespace = 'mini-chess'
$base = Join-Path $PSScriptRoot '..\base'

kubectl --context $context --request-timeout=10s apply -f (Join-Path $base 'namespace.yaml')

$existing = kubectl --context $context -n $namespace --request-timeout=10s get secret mini-chess-secrets --ignore-not-found -o name
if (-not $existing) {
    $secret = @{
        apiVersion = 'v1'
        kind = 'Secret'
        metadata = @{ name = 'mini-chess-secrets' }
        type = 'Opaque'
        stringData = @{
            POSTGRES_PASSWORD = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
            JWT_SECRET = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
        }
    }
    $secret | ConvertTo-Json -Depth 4 -Compress | kubectl --context $context -n $namespace --request-timeout=10s create -f -
}

kubectl --context $context --request-timeout=30s apply -k $base
kubectl --context $context -n $namespace rollout status deployment/postgres --timeout=240s
kubectl --context $context -n $namespace rollout status statefulset/kafka --timeout=240s
kubectl --context $context -n $namespace wait --for=condition=complete job/kafka-topics --timeout=360s
