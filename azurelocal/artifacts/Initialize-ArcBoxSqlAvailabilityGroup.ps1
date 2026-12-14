#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9-]{1,15}$')][string]$PrimaryVmName,
    [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z0-9-]{1,15}$')][string]$SecondaryVmName,
    [Parameter(Mandatory = $true)][ipaddress]$PrimaryIPAddress,
    [Parameter(Mandatory = $true)][ipaddress]$SecondaryIPAddress,
    [Parameter(Mandatory = $true)][pscredential]$Credential,
    [ValidateRange(1, 3600)][int]$TimeoutSeconds = 900,
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
$databases = @('ArcBoxDemo', 'AdventureWorksLT2022')
$groupName = 'ArcBoxAG'

function Invoke-ArcBoxAgSql {
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.Runspaces.PSSession]$Session,
        [Parameter(Mandatory = $true)][string]$Query,
        [int]$QueryTimeout = 180
    )

    Invoke-Command -Session $Session -ArgumentList $Query, $QueryTimeout -ErrorAction Stop -ScriptBlock {
        param($Sql, $Timeout)
        $ErrorActionPreference = 'Stop'
        $connection = New-Object System.Data.SqlClient.SqlConnection 'Server=localhost;Database=master;Integrated Security=True;TrustServerCertificate=True;Application Name=ArcBoxAG;Connect Timeout=30'
        try {
            $connection.Open()
            $command = $connection.CreateCommand()
            $command.CommandText = $Sql
            $command.CommandTimeout = $Timeout
            $adapter = New-Object System.Data.SqlClient.SqlDataAdapter $command
            $table = New-Object System.Data.DataTable
            [void]$adapter.Fill($table)
            foreach ($row in $table.Rows) {
                $values = [ordered]@{}
                foreach ($column in $table.Columns) {
                    $value = $row[$column.ColumnName]
                    $values[$column.ColumnName] = if ($value -is [DBNull]) { $null } else { $value }
                }
                [pscustomobject]$values
            }
        } finally {
            if ($null -ne $adapter) { $adapter.Dispose() }
            if ($null -ne $command) { $command.Dispose() }
            $connection.Dispose()
        }
    }
}

function Test-ArcBoxAgReplicaState {
    param(
        [object[]]$Rows,
        [string[]]$Databases,
        [ValidateSet('PRIMARY', 'SECONDARY')][string]$Role
    )

    if ($Rows.Count -ne $Databases.Count) { return $false }
    foreach ($database in $Databases) {
        $row = @($Rows | Where-Object database_name -eq $database)
        if ($row.Count -ne 1 -or $row[0].role_desc -ne $Role -or
            $row[0].operational_state_desc -ne 'ONLINE' -or
            $row[0].connected_state_desc -ne 'CONNECTED' -or
            $row[0].database_state_desc -ne 'ONLINE' -or
            $row[0].synchronization_state_desc -ne 'SYNCHRONIZED' -or
            $row[0].synchronization_health_desc -ne 'HEALTHY' -or
            $row[0].is_suspended -ne 0) {
            return $false
        }
    }
    return $true
}

function Wait-ArcBoxAgSynchronization {
    param(
        [System.Management.Automation.Runspaces.PSSession]$PrimarySession,
        [System.Management.Automation.Runspaces.PSSession]$SecondarySession,
        [string[]]$Databases,
        [hashtable]$ProbeTokens,
        [int]$TimeoutSeconds
    )

    $healthQuery = @'
SELECT d.name AS database_name, ars.role_desc, ars.operational_state_desc,
       ars.connected_state_desc, drs.database_state_desc,
       drs.synchronization_state_desc, drs.synchronization_health_desc, drs.is_suspended
FROM sys.availability_groups ag
JOIN sys.dm_hadr_availability_replica_states ars ON ars.group_id = ag.group_id AND ars.is_local = 1
JOIN sys.dm_hadr_database_replica_states drs ON drs.group_id = ag.group_id AND drs.is_local = 1
JOIN sys.databases d ON d.database_id = drs.database_id
WHERE ag.name = N'ArcBoxAG';
'@
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        $primaryState = @(Invoke-ArcBoxAgSql -Session $PrimarySession -Query $healthQuery)
        $secondaryState = @(Invoke-ArcBoxAgSql -Session $SecondarySession -Query $healthQuery)
        $healthy = (Test-ArcBoxAgReplicaState -Rows $primaryState -Databases $Databases -Role PRIMARY) -and
            (Test-ArcBoxAgReplicaState -Rows $secondaryState -Databases $Databases -Role SECONDARY)
        if ($healthy) {
            foreach ($database in $Databases) {
                $probe = Invoke-ArcBoxAgSql -Session $SecondarySession -Query "USE [$database]; IF OBJECT_ID(N'dbo.ArcBoxAgSyncProbe', N'U') IS NOT NULL SELECT CONVERT(varchar(36), Token) AS Token FROM dbo.ArcBoxAgSyncProbe WHERE Id = 1;"
                if ($probe.Token -ne $ProbeTokens[$database]) { $healthy = $false }
            }
            if ($healthy) {
                Write-Host 'Both replicas are ONLINE; both databases are SYNCHRONIZED and replicated probe transactions are readable on SQL2.'
                return
            }
        }
        Write-Host "Waiting for availability-group synchronization. Primary: $($primaryState | ConvertTo-Json -Compress). Secondary: $($secondaryState | ConvertTo-Json -Compress)."
        Start-Sleep -Seconds 10
    } while ((Get-Date) -lt $deadline)
    throw "ArcBoxAG did not become ONLINE and SYNCHRONIZED with matching probe transactions within $TimeoutSeconds seconds."
}

function Copy-ArcBoxAgFile {
    param($SourceSession, $DestinationSession, [string]$SourcePath, [string]$DestinationPath)

    $temporaryPath = Join-Path ([System.IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString() + '.arcbox')
    try {
        Copy-Item -LiteralPath $SourcePath -FromSession $SourceSession -Destination $temporaryPath -ErrorAction Stop
        Copy-Item -LiteralPath $temporaryPath -ToSession $DestinationSession -Destination $DestinationPath -Force -ErrorAction Stop
    } finally {
        Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
    }
}

$sessions = @()
try {
    if ($PrimaryVmName -eq $SecondaryVmName -or $PrimaryIPAddress.Equals($SecondaryIPAddress)) {
        throw 'Availability replicas require different VMs and IP addresses.'
    }
    $primarySession = New-PSSession -VMName $PrimaryVmName -Credential $Credential -ErrorAction Stop
    $sessions += $primarySession
    $secondarySession = New-PSSession -VMName $SecondaryVmName -Credential $Credential -ErrorAction Stop
    $sessions += $secondarySession

    if (-not $VerifyOnly) {
        $replicaConfiguration = @{}
        foreach ($session in $sessions) {
            $replicaConfiguration[$session.InstanceId.ToString()] = Invoke-Command -Session $session -ErrorAction Stop -ScriptBlock {
                $ErrorActionPreference = 'Stop'
                if (-not (Get-Module -ListAvailable SqlServer)) {
                    Install-PackageProvider -Name NuGet -Force -ErrorAction Stop | Out-Null
                    Install-Module SqlServer -Scope AllUsers -Force -AllowClobber -ErrorAction Stop
                }
                Import-Module SqlServer -ErrorAction Stop
                $service = Get-Service MSSQLSERVER -ErrorAction Stop
                if ($service.Status -ne 'Running') {
                    Start-Service MSSQLSERVER
                    $service.WaitForStatus('Running', [TimeSpan]::FromMinutes(5))
                }
                $server = Invoke-Sqlcmd -ServerInstance localhost -TrustServerCertificate -AbortOnError -ErrorAction Stop -Query @'
SELECT CONVERT(int, SERVERPROPERTY('ProductMajorVersion')) AS MajorVersion,
       CONVERT(int, SERVERPROPERTY('EngineEdition')) AS Edition,
       CONVERT(int, SERVERPROPERTY('IsHadrEnabled')) AS HadrEnabled,
       CONVERT(nvarchar(128), @@SERVERNAME) AS ServerName;
'@
                if ($server.MajorVersion -lt 14 -or $server.Edition -ne 3) {
                    throw 'A clusterless two-database AG requires SQL Server 2017 or later, Developer or Enterprise edition.'
                }
                $restart = $false
                if ($server.ServerName -ne $env:COMPUTERNAME) {
                    $oldName = $server.ServerName.Replace("'", "''")
                    $newName = $env:COMPUTERNAME.Replace("'", "''")
                    Invoke-Sqlcmd -TrustServerCertificate -AbortOnError -ErrorAction Stop -Query @"
IF EXISTS (SELECT 1 FROM sys.availability_groups)
    THROW 51000, 'Cannot rename SQL metadata while an availability group exists.', 1;
EXEC master.dbo.sp_dropserver @server = N'$oldName';
EXEC master.dbo.sp_addserver @server = N'$newName', @local = 'local';
"@
                    $restart = $true
                }
                if ($server.HadrEnabled -ne 1) {
                    Enable-SqlAlwaysOn -ServerInstance localhost -Force -NoServiceRestart -ErrorAction Stop | Out-Null
                    $restart = $true
                }
                $computer = New-Object Microsoft.SqlServer.Management.Smo.Wmi.ManagedComputer
                $tcp = $computer.ServerInstances['MSSQLSERVER'].ServerProtocols['Tcp']
                if ($null -eq $tcp) { throw 'The MSSQLSERVER TCP protocol was not found.' }
                if (-not $tcp.IsEnabled) { $tcp.IsEnabled = $true; $restart = $true }
                $ipAll = $tcp.IPAddresses['IPAll']
                if ($ipAll.IPAddressProperties['TcpPort'].Value -ne '1433' -or $ipAll.IPAddressProperties['TcpDynamicPorts'].Value -ne '') {
                    $ipAll.IPAddressProperties['TcpPort'].Value = '1433'
                    $ipAll.IPAddressProperties['TcpDynamicPorts'].Value = ''
                    $restart = $true
                }
                if ($restart) {
                    $tcp.Alter()
                    Restart-Service MSSQLSERVER -Force
                }
                $ready = $false
                for ($attempt = 1; $attempt -le 30; $attempt++) {
                    try {
                        Invoke-Sqlcmd -TrustServerCertificate -AbortOnError -ErrorAction Stop -Query "IF ISNULL(CONVERT(int, SERVERPROPERTY('IsHadrEnabled')), 0) <> 1 THROW 51000, 'Always On is not enabled.', 1;" | Out-Null
                        $ready = $true
                        break
                    } catch {
                        if ($attempt -eq 30) { throw }
                        Write-Warning "Waiting for SQL after HADR configuration: $($_.Exception.Message)"
                        Start-Sleep -Seconds 10
                    }
                }
                if (-not $ready) { throw 'SQL Server did not become ready after enabling Always On.' }
                $paths = Invoke-Sqlcmd -TrustServerCertificate -AbortOnError -ErrorAction Stop -Query @'
SELECT CONVERT(nvarchar(4000), SERVERPROPERTY('InstanceDefaultDataPath')) AS DataPath,
       CONVERT(nvarchar(4000), SERVERPROPERTY('InstanceDefaultLogPath')) AS LogPath;
'@
                $workPath = Join-Path $paths.DataPath 'ArcBoxAG'
                New-Item -Path $workPath -ItemType Directory -Force | Out-Null
                $account = (Get-CimInstance Win32_Service -Filter "Name='MSSQLSERVER'").StartName
                if ($account -eq 'LocalSystem') { $account = 'NT AUTHORITY\SYSTEM' }
                $acl = Get-Acl $workPath
                $acl.SetAccessRule([System.Security.AccessControl.FileSystemAccessRule]::new($account, 'Modify', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
                Set-Acl -Path $workPath -AclObject $acl
                foreach ($port in @(1433, 5022)) {
                    if (-not (Get-NetFirewallRule -Name "ArcBoxAG-TCP-$port" -ErrorAction SilentlyContinue)) {
                        New-NetFirewallRule -Name "ArcBoxAG-TCP-$port" -DisplayName "ArcBox AG TCP $port" `
                            -Direction Inbound -Protocol TCP -LocalPort $port -RemoteAddress '10.10.1.0/24' -Action Allow | Out-Null
                    }
                }
                [pscustomobject]@{ WorkPath = $workPath; DataPath = $paths.DataPath; LogPath = $paths.LogPath }
            }
        }
        $primaryPaths = $replicaConfiguration[$primarySession.InstanceId.ToString()]
        $secondaryPaths = $replicaConfiguration[$secondarySession.InstanceId.ToString()]
        foreach ($session in $sessions) {
            $paths = $replicaConfiguration[$session.InstanceId.ToString()]
            $certificatePath = Join-Path $paths.WorkPath 'local.cer'
            Invoke-Command -Session $session -ArgumentList $certificatePath -ErrorAction Stop -ScriptBlock {
                param($Path)
                Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
            }
            $keyPassword = [guid]::NewGuid().ToString('N') + 'aA1!'
            $certificateExpiry = (Get-Date).AddYears(5).ToString('yyyyMMdd')
            Invoke-ArcBoxAgSql -Session $session -Query @"
IF NOT EXISTS (SELECT 1 FROM sys.symmetric_keys WHERE name = N'##MS_DatabaseMasterKey##')
    CREATE MASTER KEY ENCRYPTION BY PASSWORD = '$keyPassword';
IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = N'ArcBoxAG_Local')
    CREATE CERTIFICATE [ArcBoxAG_Local] WITH SUBJECT = 'ArcBox AG endpoint', EXPIRY_DATE = '$certificateExpiry';
BACKUP CERTIFICATE [ArcBoxAG_Local] TO FILE = N'$($certificatePath.Replace("'", "''"))';
IF EXISTS (SELECT 1 FROM sys.database_mirroring_endpoints WHERE name <> N'ArcBoxAG_Endpoint')
    THROW 51000, 'Another mirroring endpoint already exists; refusing to replace it.', 1;
IF NOT EXISTS (SELECT 1 FROM sys.endpoints WHERE name = N'ArcBoxAG_Endpoint')
    CREATE ENDPOINT [ArcBoxAG_Endpoint] STATE = STARTED AS TCP (LISTENER_PORT = 5022)
    FOR DATABASE_MIRRORING (ROLE = ALL, AUTHENTICATION = CERTIFICATE [ArcBoxAG_Local], ENCRYPTION = REQUIRED ALGORITHM AES);
ALTER ENDPOINT [ArcBoxAG_Endpoint] STATE = STARTED;
"@ | Out-Null
        }
        Copy-ArcBoxAgFile $primarySession $secondarySession (Join-Path $primaryPaths.WorkPath 'local.cer') (Join-Path $secondaryPaths.WorkPath 'peer.cer')
        Copy-ArcBoxAgFile $secondarySession $primarySession (Join-Path $secondaryPaths.WorkPath 'local.cer') (Join-Path $primaryPaths.WorkPath 'peer.cer')
        foreach ($session in $sessions) {
            $peerPath = (Join-Path $replicaConfiguration[$session.InstanceId.ToString()].WorkPath 'peer.cer').Replace("'", "''")
            $peerPassword = [guid]::NewGuid().ToString('N') + 'aA1!'
            Invoke-ArcBoxAgSql -Session $session -Query @"
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'ArcBoxAG_Peer')
    CREATE LOGIN [ArcBoxAG_Peer] WITH PASSWORD = '$peerPassword', CHECK_POLICY = ON;
IF NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE name = N'ArcBoxAG_Peer')
    CREATE USER [ArcBoxAG_Peer] FOR LOGIN [ArcBoxAG_Peer];
IF NOT EXISTS (SELECT 1 FROM sys.certificates WHERE name = N'ArcBoxAG_Peer')
    CREATE CERTIFICATE [ArcBoxAG_Peer] AUTHORIZATION [ArcBoxAG_Peer] FROM FILE = N'$peerPath';
GRANT CONNECT ON ENDPOINT::[ArcBoxAG_Endpoint] TO [ArcBoxAG_Peer];
"@ | Out-Null
        }
        Invoke-Command -Session $primarySession -ArgumentList $SecondaryIPAddress.ToString() -ErrorAction Stop -ScriptBlock {
            param($Peer)
            if (-not (Test-NetConnection $Peer -Port 5022 -InformationLevel Quiet -WarningAction SilentlyContinue)) { throw "Primary cannot reach SQL2 endpoint at ${Peer}:5022." }
        }
        Invoke-Command -Session $secondarySession -ArgumentList $PrimaryIPAddress.ToString() -ErrorAction Stop -ScriptBlock {
            param($Peer)
            if (-not (Test-NetConnection $Peer -Port 5022 -InformationLevel Quiet -WarningAction SilentlyContinue)) { throw "SQL2 cannot reach primary endpoint at ${Peer}:5022." }
        }

        Invoke-ArcBoxAgSql -Session $primarySession -Query @"
IF NOT EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = N'ArcBoxAG')
    CREATE AVAILABILITY GROUP [ArcBoxAG] WITH (CLUSTER_TYPE = NONE)
    FOR REPLICA ON
        N'$PrimaryVmName' WITH (ENDPOINT_URL = N'TCP://$($PrimaryIPAddress.ToString()):5022', AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
            FAILOVER_MODE = MANUAL, SEEDING_MODE = MANUAL, SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL)),
        N'$SecondaryVmName' WITH (ENDPOINT_URL = N'TCP://$($SecondaryIPAddress.ToString()):5022', AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
            FAILOVER_MODE = MANUAL, SEEDING_MODE = MANUAL, SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL));
IF NOT EXISTS (SELECT 1 FROM sys.availability_groups ag JOIN sys.dm_hadr_availability_replica_states r ON r.group_id = ag.group_id
    WHERE ag.name = N'ArcBoxAG' AND ag.cluster_type_desc = N'NONE' AND r.is_local = 1 AND r.role_desc = N'PRIMARY')
    THROW 51000, 'ArcBoxAG exists with a different topology or primary; no automatic failback will be attempted.', 1;
"@ | Out-Null
        Invoke-ArcBoxAgSql -Session $secondarySession -Query @'
IF NOT EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = N'ArcBoxAG')
    ALTER AVAILABILITY GROUP [ArcBoxAG] JOIN WITH (CLUSTER_TYPE = NONE);
'@ | Out-Null

        foreach ($database in $databases) {
            $primaryDatabase = Invoke-ArcBoxAgSql -Session $primarySession -Query "SELECT d.state_desc, d.group_database_id, d.is_encrypted, ag.name AS GroupName FROM sys.databases d LEFT JOIN sys.availability_databases_cluster adc ON adc.group_database_id = d.group_database_id LEFT JOIN sys.availability_groups ag ON ag.group_id = adc.group_id WHERE d.name = N'$database';"
            if ($null -eq $primaryDatabase -or $primaryDatabase.state_desc -ne 'ONLINE' -or $primaryDatabase.is_encrypted -ne 0) {
                throw "Primary database '$database' must exist, be ONLINE, and not use TDE before seeding."
            }
            if ($null -ne $primaryDatabase.group_database_id -and $primaryDatabase.GroupName -ne $groupName) {
                throw "Primary database '$database' already belongs to another availability group."
            }
            $secondaryDatabase = Invoke-ArcBoxAgSql -Session $secondarySession -Query "SELECT group_database_id FROM sys.databases WHERE name = N'$database';"
            if ($null -ne $secondaryDatabase.group_database_id) {
                if ($secondaryDatabase.group_database_id -ne $primaryDatabase.group_database_id) { throw "'$database' belongs to another availability group on SQL2." }
                Invoke-ArcBoxAgSql -Session $secondarySession -Query "ALTER DATABASE [$database] SET HADR RESUME;" | Out-Null
                continue
            }
            $canReplace = Invoke-Command -Session $secondarySession -ScriptBlock { Test-Path 'C:\ArcBox\SqlAvailabilityReplica.pending' } -ErrorAction Stop
            if ($null -ne $secondaryDatabase -and -not $canReplace) {
                throw "SQL2 already contains an unjoined '$database'. Refusing to overwrite an existing database outside initial replica provisioning."
            }
            $fullBackup = Join-Path $primaryPaths.WorkPath "$database.bak"
            $logBackup = Join-Path $primaryPaths.WorkPath "$database.trn"
            Invoke-ArcBoxAgSql -Session $primarySession -Query @"
IF EXISTS (SELECT 1 FROM sys.databases WHERE name = N'$database' AND recovery_model_desc <> N'FULL')
    ALTER DATABASE [$database] SET RECOVERY FULL;
BACKUP DATABASE [$database] TO DISK = N'$($fullBackup.Replace("'", "''"))' WITH INIT, COMPRESSION, CHECKSUM;
BACKUP LOG [$database] TO DISK = N'$($logBackup.Replace("'", "''"))' WITH INIT, CHECKSUM;
"@ -QueryTimeout 600 | Out-Null
            $secondaryFullBackup = Join-Path $secondaryPaths.WorkPath "$database.bak"
            $secondaryLogBackup = Join-Path $secondaryPaths.WorkPath "$database.trn"
            Copy-ArcBoxAgFile $primarySession $secondarySession $fullBackup $secondaryFullBackup
            Copy-ArcBoxAgFile $primarySession $secondarySession $logBackup $secondaryLogBackup
            $fileList = @(Invoke-ArcBoxAgSql -Session $secondarySession -Query "RESTORE FILELISTONLY FROM DISK = N'$($secondaryFullBackup.Replace("'", "''"))';")
            $moves = foreach ($file in $fileList) {
                if ($file.Type -notin @('D', 'L')) { throw "Unsupported file type '$($file.Type)' in '$database' backup." }
                $directory = if ($file.Type -eq 'L') { $secondaryPaths.LogPath } else { $secondaryPaths.DataPath }
                $extension = if ($file.Type -eq 'L') { 'ldf' } else { 'mdf' }
                $destination = (Join-Path $directory "$($database)_AG_$($file.FileId).$extension").Replace("'", "''")
                "MOVE N'$($file.LogicalName.Replace("'", "''"))' TO N'$destination'"
            }
            if ($moves.Count -eq 0) { throw "No database files found in '$database' backup." }
            if ($null -ne $secondaryDatabase) {
                Write-Warning "Replacing the factory '$database' database on the new SQL2 replica with a backup of the primary."
                Invoke-ArcBoxAgSql -Session $secondarySession -Query "IF DATABASEPROPERTYEX(N'$database', 'Status') = 'ONLINE' ALTER DATABASE [$database] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;" | Out-Null
            }
            Invoke-ArcBoxAgSql -Session $secondarySession -Query @"
RESTORE DATABASE [$database] FROM DISK = N'$($secondaryFullBackup.Replace("'", "''"))' WITH NORECOVERY, REPLACE, CHECKSUM, $($moves -join ', ');
RESTORE LOG [$database] FROM DISK = N'$($secondaryLogBackup.Replace("'", "''"))' WITH NORECOVERY, CHECKSUM;
"@ -QueryTimeout 600 | Out-Null
            Invoke-ArcBoxAgSql -Session $primarySession -Query @"
IF NOT EXISTS (SELECT 1 FROM sys.availability_databases_cluster WHERE database_name = N'$database')
    ALTER AVAILABILITY GROUP [ArcBoxAG] ADD DATABASE [$database];
"@ | Out-Null
            Invoke-ArcBoxAgSql -Session $secondarySession -Query "ALTER DATABASE [$database] SET HADR AVAILABILITY GROUP = [ArcBoxAG];" | Out-Null
        }
        $webLogin = Invoke-ArcBoxAgSql -Session $primarySession -Query "SELECT CONVERT(varchar(max), sid, 1) AS Sid, CONVERT(varchar(max), password_hash, 1) AS PasswordHash FROM sys.sql_logins WHERE name = N'arcboxweb';"
        if ($null -eq $webLogin) { throw 'The primary arcboxweb login is missing.' }
        Invoke-ArcBoxAgSql -Session $secondarySession -Query @"
IF NOT EXISTS (SELECT 1 FROM sys.sql_logins WHERE name = N'arcboxweb')
    CREATE LOGIN [arcboxweb] WITH PASSWORD = $($webLogin.PasswordHash) HASHED, SID = $($webLogin.Sid), CHECK_POLICY = OFF;
IF SUSER_SID(N'arcboxweb') <> $($webLogin.Sid)
    THROW 51000, 'The SQL2 arcboxweb login SID differs from the primary.', 1;
ALTER LOGIN [arcboxweb] WITH PASSWORD = $($webLogin.PasswordHash) HASHED;
"@ | Out-Null
    }
    $probeTokens = @{}
    foreach ($database in $databases) {
        if (-not $VerifyOnly) {
            $token = [guid]::NewGuid().ToString()
            Invoke-ArcBoxAgSql -Session $primarySession -Query @"
USE [$database];
IF OBJECT_ID(N'dbo.ArcBoxAgSyncProbe', N'U') IS NULL
    CREATE TABLE dbo.ArcBoxAgSyncProbe (Id int NOT NULL PRIMARY KEY CHECK (Id = 1), Token uniqueidentifier NOT NULL);
IF EXISTS (SELECT 1 FROM dbo.ArcBoxAgSyncProbe WHERE Id = 1)
    UPDATE dbo.ArcBoxAgSyncProbe SET Token = '$token' WHERE Id = 1;
ELSE INSERT dbo.ArcBoxAgSyncProbe (Id, Token) VALUES (1, '$token');
"@ | Out-Null
        }
        $probe = Invoke-ArcBoxAgSql -Session $primarySession -Query "SELECT CONVERT(varchar(36), Token) AS Token FROM [$database].dbo.ArcBoxAgSyncProbe WHERE Id = 1;"
        if ([string]::IsNullOrWhiteSpace($probe.Token)) { throw "Replication probe is missing from '$database'." }
        $probeTokens[$database] = $probe.Token
    }
    Wait-ArcBoxAgSynchronization -PrimarySession $primarySession -SecondarySession $secondarySession `
        -Databases $databases -ProbeTokens $probeTokens -TimeoutSeconds $TimeoutSeconds
    if (-not $VerifyOnly) {
        Invoke-Command -Session $secondarySession -ScriptBlock {
            Remove-Item -LiteralPath 'C:\ArcBox\SqlAvailabilityReplica.pending' -Force -ErrorAction SilentlyContinue
        } -ErrorAction Stop
    }
} finally {
    foreach ($session in $sessions) { Remove-PSSession $session -ErrorAction SilentlyContinue }
}
