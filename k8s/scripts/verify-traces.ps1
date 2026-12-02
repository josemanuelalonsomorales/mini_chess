#Requires -Version 7.4
param([int]$AppPort=18179)
$ErrorActionPreference='Stop'
$PSNativeCommandUseErrorActionPreference=$true
$started=[DateTime]::UtcNow.AddSeconds(-1).ToString('yyyy-MM-ddTHH:mm:ssZ')
pwsh -NoProfile -File (Join-Path $PSScriptRoot 'verify-app.ps1') -Port $AppPort

$cases=[ordered]@{
    'GET /api/juego'=@('game-service','GetGameState')
    'POST /api/usuarios/registro'=@('users-service','RegisterUser','users.events')
    'POST /api/usuarios/login'=@('users-service','LoginUser')
    'POST /api/mover'=@('game-service','MakeMove','games.events')
    'POST /api/reiniciar'=@('game-service','ResetGame','games.events')
}
$proxy='/api/v1/namespaces/observability/services/http:jaeger:http-query/proxy/api/v3'
foreach($op in $cases.Keys){
    $service,$rpc,$topic=$cases[$op]
    $found=$false
    for($i=0;$i -lt 20 -and !$found;$i++){
        $end=[DateTime]::UtcNow.AddSeconds(1).ToString('yyyy-MM-ddTHH:mm:ssZ')
        $url="$proxy/traces?query.service_name=api-gateway&query.operation_name=$([uri]::EscapeDataString($op))&query.start_time_min=$started&query.start_time_max=$end&query.search_depth=30"
        try {$rows=kubectl --context docker-desktop get --raw $url 2>$null} catch {Start-Sleep 2;continue}
        $index=@{}
        foreach($row in $rows){
            foreach($resource in ($row | ConvertFrom-Json).result.resourceSpans){
                $name=($resource.resource.attributes | Where-Object key -eq 'service.name').value.stringValue
                foreach($span in $resource.scopeSpans.spans){
                    $index[$span.spanId]=@{name="$name|$($span.name)"; parent=$span.parentSpanId; trace=$span.traceId; kind=$span.kind}
                }
            }
        }
        foreach($leaf in $index.Values){
            if($topic){
                if($leaf.name -ne "events-consumer|$topic process" -or $leaf.kind -ne 5){continue}
            }elseif($leaf.name -notlike "$service|*/$rpc"){continue}
            $chain=@()
            $node=$leaf
            while($node){
                $chain+=$node.name
                if(!$node.parent -or !$index.ContainsKey($node.parent)){break}
                $node=$index[$node.parent]
                if($node.trace -ne $leaf.trace){throw 'Referencia entre trazas distintas.'}
            }
            if(($chain -contains "api-gateway|$op") -and ($chain -like "$service|*/$rpc") -and ($chain -like "api-gateway|*/$rpc") -and (!$topic -or ($chain -contains "$service|$topic send"))){
                Write-Output "$op  $($leaf.trace)  $($chain -join ' <- ')"
                $found=$true
                break
            }
        }
        if(!$found){Start-Sleep 2}
    }
    if(!$found){throw "Jaeger no devolvió la cadena completa de $op."}
}
