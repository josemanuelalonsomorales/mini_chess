#Requires -Version 7.4
param(
    [ValidateSet('game-service', 'users-service', 'events-consumer', 'api-gateway', 'nginx-gateway')]
    [string[]]$Images,
    [ValidatePattern('^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$')]
    [string]$Tag
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$kube = @('--context', 'docker-desktop', '-n', 'mini-chess')
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$builds = [ordered]@{
    'game-service'    = 'services/game-service/Dockerfile'
    'users-service'   = 'services/users-service/Dockerfile'
    'events-consumer' = 'services/events-consumer/Dockerfile'
    'api-gateway'     = 'api-gateway/Dockerfile'
    'nginx-gateway'   = 'nginx-gateway/Dockerfile'
}
if (-not $Images) { $Images = @($builds.Keys) }
$run = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$archive = [IO.Path]::GetTempFileName()
$pods = [ordered]@{}
try {
    kubectl @kube apply -f (Join-Path $root 'k8s/build/registry.yaml')
    kubectl @kube rollout status deployment/image-registry --timeout=120s
    tar.exe -C $root --exclude='*.exe' --exclude='.env*' --exclude='.git' --exclude='*.pem' --exclude='*.key' -cf $archive proto services api-gateway nginx-gateway
    foreach ($name in ($Images | Select-Object -Unique)) {
        $destination = "image-registry:5000/mini-chess/${name}:$Tag"
        if (-not $Tag) {
            $manifestPath = Join-Path $root "k8s/app/$name.yaml"
            $image = (kubectl @kube create --dry-run=client -f $manifestPath -o 'jsonpath={.spec.template.spec.containers[*].image}' | Out-String).Trim()
            $prefix = "127.0.0.1:30500/mini-chess/${name}:"
            if (-not $image.StartsWith($prefix)) { throw "Referencia de imagen inesperada en $manifestPath." }
            $destination = 'image-registry:5000/mini-chess/' + $name + ':' + $image.Substring($prefix.Length)
        }
        $pod = "build-$name-$run"
        $pods[$name] = $pod
        $manifest = @{
            apiVersion = 'v1'
            kind = 'Pod'
            metadata = @{ name = $pod; labels = @{ 'app.kubernetes.io/component' = 'image-build'; 'sidecar.istio.io/inject' = 'false' } }
            spec = @{
                restartPolicy = 'Never'
                activeDeadlineSeconds = 900
                automountServiceAccountToken = $false
                containers = @(@{
                    name = 'kaniko'
                    image = 'ghcr.io/osscontainertools/kaniko:v1.29.2-debug'
                    command = @('/busybox/sh', '-ec', @'
while [ ! -f /context/.uploaded ]; do sleep 1; done; exec /kaniko/executor --context=dir:///context --dockerfile="/context/$DOCKERFILE" --destination="$DESTINATION" --insecure-registry=image-registry:5000 --build-arg=GOMAXPROCS=2
'@)
                    env = @(
                        @{ name = 'DOCKERFILE'; value = $builds[$name] }
                        @{ name = 'DESTINATION'; value = $destination }
                    )
                    resources = @{ requests = @{ cpu = '250m'; memory = '256Mi' }; limits = @{ cpu = '2'; memory = '1Gi' } }
                    volumeMounts = @(@{ name = 'context'; mountPath = '/context' })
                })
                volumes = @(@{ name = 'context'; emptyDir = @{} })
            }
        }
        $manifest | ConvertTo-Json -Depth 12 -Compress | kubectl @kube create -f -
    }
    $inputRoot = Split-Path -Parent $archive
    $inputName = Split-Path -Leaf $archive
    Push-Location $inputRoot
    try {
        foreach ($pod in $pods.Values) {
            kubectl @kube wait --for=condition=Ready "pod/$pod" --timeout=180s
            kubectl @kube cp $inputName "${pod}:/context/source.tar"
            kubectl @kube exec $pod -- /busybox/sh -ec 'tar -xf /context/source.tar -C /context; rm /context/source.tar; touch /context/.uploaded'
        }
    }
    finally { Pop-Location }
    foreach ($pod in $pods.Values) {
        kubectl @kube wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$pod" --timeout=600s
    }
}
finally { Remove-Item -LiteralPath $archive -Force }
