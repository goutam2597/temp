<#
  Checks which API endpoints a live TeamPulse server has.

  Signs in with your account (you type the password; it is not saved or printed),
  then sends only GET requests. Nothing is created or changed on the server,
  except one sign-in token that is revoked again at the end.

  Writes the results to scripts\probe_result.txt with the token removed.

  Usage:
    powershell -ExecutionPolicy Bypass -File scripts\probe_live_api.ps1 -BaseUrl https://your-server -Email you@company.com
#>
param(
  [Parameter(Mandatory = $true)][string]$BaseUrl,
  [Parameter(Mandatory = $true)][string]$Email
)

$ErrorActionPreference = 'Stop'
$BaseUrl = $BaseUrl.TrimEnd('/')
$api = "$BaseUrl/api/v1"
$out = Join-Path $PSScriptRoot 'probe_result.txt'
$lines = New-Object System.Collections.Generic.List[string]
function Add-Line([string]$s) { $lines.Add($s); Write-Host $s }

function Invoke-Probe([string]$Method, [string]$Path, $Body = $null, [string]$Token = $null) {
  $headers = @{ Accept = 'application/json' }
  if ($Token) { $headers.Authorization = "Bearer $Token" }
  $req = @{ Uri = "$api$Path"; Method = $Method; Headers = $headers; UseBasicParsing = $true; TimeoutSec = 30 }
  if ($Body) { $req.Body = ($Body | ConvertTo-Json -Depth 6); $req.ContentType = 'application/json' }
  try {
    $r = Invoke-WebRequest @req
    return @{ Status = [int]$r.StatusCode; Body = $r.Content }
  } catch [System.Net.WebException] {
    $resp = $_.Exception.Response
    if ($null -eq $resp) { return @{ Status = 0; Body = $_.Exception.Message } }
    $reader = New-Object System.IO.StreamReader($resp.GetResponseStream())
    return @{ Status = [int]$resp.StatusCode; Body = $reader.ReadToEnd() }
  }
}

function Hide-Secrets([string]$s) {
  if (-not $s) { return '' }
  $s = $s -replace '"(token|access_token|device_token|refresh_token|password|upload_url|url)"\s*:\s*"[^"]*"', '"$1":"<hidden>"'
  if ($s.Length -gt 1500) { $s = $s.Substring(0, 1500) + ' ...(truncated)' }
  return $s
}

$secure = Read-Host -AsSecureString "Password for $Email"
$plain = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure))

$login = Invoke-Probe POST '/auth/login' @{ email = $Email; password = $plain }
if ($login.Body -match 'mfa_required') {
  $code = Read-Host 'MFA code'
  $login = Invoke-Probe POST '/auth/login' @{ email = $Email; password = $plain; mfa_code = $code }
}
$plain = $null

Add-Line "Server: $BaseUrl"
Add-Line "POST /auth/login -> $($login.Status)"
Add-Line ("  " + (Hide-Secrets $login.Body))
if ($login.Status -ne 200) { $lines | Set-Content -Encoding utf8 $out; Write-Host "Sign-in failed. Results in $out"; exit 1 }

$json = $login.Body | ConvertFrom-Json
$data = if ($json.data) { $json.data } else { $json }
$token = @($data.token, $data.access_token, $data.device_token) | Where-Object { $_ } | Select-Object -First 1

# Endpoints the agent already uses, plus the ones in question.
$gets = @(
  '/me', '/users/me', '/auth/me', '/profile', '/employees/me', '/me/summary',
  '/tasks', '/me/tasks', '/admin/tasks', '/projects',
  '/devices/config', '/devices/permissions', '/tracking-policy',
  '/work-sessions/current', '/break-types', '/breaks/types'
)
foreach ($p in $gets) {
  $r = Invoke-Probe GET $p $null $token
  Add-Line ""
  Add-Line "GET $p -> $($r.Status)"
  Add-Line ("  " + (Hide-Secrets $r.Body))
}

# Session action routes: a GET on a POST-only route answers 405 (exists) instead of 404 (missing).
# No action is performed.
$cur = Invoke-Probe GET '/work-sessions/current' $null $token
$sid = $null
try { $c = ($cur.Body | ConvertFrom-Json); $cd = if ($c.data) { $c.data } else { $c }; $sid = @($cd.session_uuid, $cd.uuid, $cd.id) | Where-Object { $_ } | Select-Object -First 1 } catch {}
if (-not $sid) { $sid = '00000000-0000-0000-0000-000000000000' }
Add-Line ""
Add-Line "Route existence check (GET on action routes; 405 = route exists, 404 = missing):"
foreach ($a in 'pause', 'resume', 'break', 'breaks', 'break/start', 'break/end', 'start-break', 'end-break', 'end', 'stop', 'clock-out', 'task') {
  $r = Invoke-Probe GET "/work-sessions/$sid/$a" $null $token
  Add-Line "  /work-sessions/{id}/$a -> $($r.Status)"
}
foreach ($p in '/openapi.json', '/docs') {
  try { $s = (Invoke-WebRequest -Uri "$BaseUrl$p" -UseBasicParsing -TimeoutSec 20).StatusCode } catch { $s = 'no' }
  Add-Line "  $BaseUrl$p -> $s"
}

# Revoke the token this script created.
$null = Invoke-Probe POST '/auth/logout' $null $token
$lines | Set-Content -Encoding utf8 $out
Write-Host ""
Write-Host "Done. Results (no token or password) saved to $out"
