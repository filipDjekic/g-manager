param([ValidateNotNullOrEmpty()][string]$OwnerEmail,[ValidatePattern('^[a-f0-9]{12,64}$')][string]$ExpectedMysqlContainer)

$ErrorActionPreference = 'Stop'
$repositoryRoot = Split-Path -Parent $PSScriptRoot
$seedPath = Join-Path $repositoryRoot 'gm\src\main\resources\db\dev\seed_playground.sql'

if (-not (Test-Path -LiteralPath $seedPath)) {
    throw "Development seed not found: $seedPath"
}

$previousOutputEncoding = $OutputEncoding
Push-Location $repositoryRoot
try {
    $mysqlContainer = docker compose ps --status running -q mysql
    if ($LASTEXITCODE -ne 0 -or -not $mysqlContainer) {
        throw 'MySQL Compose service is not running. Run docker compose up --build -d first.'
    }
    if ($ExpectedMysqlContainer -and $mysqlContainer -cne $ExpectedMysqlContainer) {
        throw 'Development seed refused a different MySQL container.'
    }
    if (-not $OwnerEmail) {
        $compose = docker compose config --format json | Out-String
        if ($LASTEXITCODE -ne 0) {
            throw 'Could not resolve the Compose bootstrap OWNER configuration.'
        }
        $OwnerEmail = ($compose | ConvertFrom-Json).services.backend.environment.INITIAL_OWNER_EMAIL
        if (-not $OwnerEmail) { $OwnerEmail = 'owner@elitegaming.com' }
    }
    $OwnerEmail = $OwnerEmail.Trim()
    if (-not $OwnerEmail) { throw 'The bootstrap OWNER email is empty.' }

    # Native-process stdin uses $OutputEncoding (ASCII by default in Windows PowerShell 5.1).
    $OutputEncoding = [System.Text.UTF8Encoding]::new($false, $true)
    $seed = $OutputEncoding.GetString([System.IO.File]::ReadAllBytes($seedPath)).TrimStart([char[]]@(0xFEFF))
    $emailHex = [BitConverter]::ToString($OutputEncoding.GetBytes($OwnerEmail)).Replace('-', '')
    $routine = 'seed_gmanager_playground_' + [Guid]::NewGuid().ToString('N')
    $seed = $seed.Replace('seed_gmanager_playground', $routine)
    $mysql = 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql --default-character-set=utf8mb4 -uroot gmanager'
    ("SET @gmanager_allow_dev_seed = 1, @gmanager_seed_owner_email = CONVERT(0x$emailHex USING utf8mb4);`n" + $seed) |
        docker exec -i $mysqlContainer sh -c $mysql
    if ($LASTEXITCODE -ne 0) {
        # mysql stops on the failed CALL, so the DROP at the end may not run.
        "DROP PROCEDURE IF EXISTS $routine;" | docker exec -i $mysqlContainer sh -c $mysql
        if ($LASTEXITCODE -ne 0) {
            throw "Development seed failed and could not clean up helper routine $routine. See the MySQL errors above."
        }
        throw 'Development seed failed. See the MySQL error above.'
    }
}
finally {
    $OutputEncoding = $previousOutputEncoding
    Pop-Location
}
