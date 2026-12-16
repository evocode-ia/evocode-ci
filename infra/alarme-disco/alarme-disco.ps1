# Alarme de disco das máquinas de dev e CI da casa (Windows).
# 75% = aviso, 85% = acionável: vira issue confidencial no engineering (gitlab.evocode.cloud), atribuída ao dono.
# Roda a cada 15 min pela tarefa agendada "Alarme de disco" (SYSTEM). Uma issue aberta por máquina: comenta quando o
# nível sobe ou desce e, acima de 85%, uma vez por dia; volta a aviso abaixo de 80% e fecha quando o disco volta
# abaixo de 70%. Se a chamada à API falha, o estado não avança e a próxima rodada tenta de novo.
param(
  [string]$Maquina = 'win-evo-build-01',
  [string]$Unidade = 'C',
  [string]$GitLab = 'https://gitlab.evocode.cloud/api/v4',
  [int]$Projeto = 107,   # evocode-ia/plataforma/engineering
  [int]$Dono = 7,        # elizandropacheco
  [string]$TokenArq = 'C:\ProgramData\alarme-disco\token',
  [string]$Estado = 'C:\ProgramData\alarme-disco\estado',
  [string]$Limpeza = 'Limpeza: tarefa agendada "GitLab Runner - limpeza" (04:30), log em C:\GitLab-Runner\limpeza.log.'
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Aviso = 75; $Acao = 85; $Normal = 70; $AcaoSai = 80
$cab = @{ 'PRIVATE-TOKEN' = (Get-Content $TokenArq -Raw).Trim() }
$base = "$GitLab/projects/$Projeto/issues"

$nivelAnt = 0; $iid = ''; $ultimo = 0
if (Test-Path $Estado) { $p = (Get-Content $Estado -Raw).Trim() -split ' '; $nivelAnt = [int]$p[0]; $iid = $p[1]; $ultimo = [long]$p[2] }
if ($iid -eq '-') { $iid = '' }

$d = Get-PSDrive $Unidade
$total = $d.Used + $d.Free
$pct = [int][math]::Ceiling(100 * $d.Used / $total)
$resumo = '{0}: {1:N1} GB usados de {2:N1} GB, {3:N1} GB livres' -f $Unidade, ($d.Used / 1GB), ($total / 1GB), ($d.Free / 1GB)
# Histerese: do acionável só sai abaixo de 80%; do aviso, só abaixo de 70%.
if ($pct -ge $Acao -or ($pct -ge $AcaoSai -and $nivelAnt -eq $Acao)) { $nivel = $Acao } elseif ($pct -ge $Aviso) { $nivel = $Aviso }
elseif ($pct -ge $Normal -and $nivelAnt -gt 0) { $nivel = $Aviso } else { $nivel = 0 }

function Api($metodo, $url, $corpo) {
  # Atribuição direta: "$json = if (...) { GetBytes() }" desmonta o byte[] em object[] no pipeline e a API devolve 400.
  $json = $null
  if ($corpo) { $json = [Text.Encoding]::UTF8.GetBytes(($corpo | ConvertTo-Json -Compress)) }
  Invoke-RestMethod -Method $metodo -Uri $url -Headers $cab -ContentType 'application/json; charset=utf-8' -Body $json -TimeoutSec 30
}
function Aberta { if (-not $script:iid) { return $false }; (Api GET "$base/$script:iid" $null).state -eq 'opened' }
function Texto($rot) {
  "{0}: ``{1}`` em **{2}%** (``{3}:``) às {4}.`n`n```````n{5}`n```````n`nAviso em 75%, acionável em 85% (volta a aviso abaixo de 80%); a issue fecha sozinha abaixo de 70%.`n`n{6}" -f `
    $rot, $Maquina, $pct, $Unidade, (Get-Date -Format 'dd/MM/yyyy HH:mm'), $resumo, $Limpeza
}
function Abre($texto, $rotulos) {
  $r = Api POST $base @{ title = "Alarme de disco: $Maquina"; description = $texto; confidential = $true; assignee_ids = @($Dono); labels = $rotulos }
  $script:iid = [string]$r.iid
}
function Comenta($texto) { Api POST "$base/$script:iid/notes" @{ body = $texto } | Out-Null }

$agora = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
try {
  if ($nivel -gt $nivelAnt) {
    if ($nivel -eq $Acao) { $rot = 'Acionável'; $rotulos = 'tipo::relato,produto::plataforma,prioridade::P2' }
    else { $rot = 'Aviso'; $rotulos = 'tipo::relato,produto::plataforma' }
    if (Aberta) {
      Comenta (Texto $rot)
      if ($nivel -eq $Acao) { Api PUT "$base/$iid" @{ add_labels = 'prioridade::P2' } | Out-Null }
    } else { Abre (Texto $rot) $rotulos }
    $ultimo = $agora
  } elseif ($nivel -lt $nivelAnt) {
    if (Aberta) {
      if ($nivel -eq 0) { Comenta (Texto 'Normalizado'); Api PUT "$base/$iid" @{ state_event = 'close'; remove_labels = 'Em andamento,Em validação,Bloqueado' } | Out-Null }
      else { Comenta (Texto 'Desceu para aviso'); Api PUT "$base/$iid" @{ remove_labels = 'prioridade::P2' } | Out-Null }
    }
    if ($nivel -eq 0) { $iid = '' }
    $ultimo = $agora
  } elseif ($nivel -eq $Acao -and ($agora - $ultimo) -ge 86400) {
    if (Aberta) { Comenta (Texto 'Segue acionável') } else { Abre (Texto 'Acionável') 'tipo::relato,produto::plataforma,prioridade::P2' }
    $ultimo = $agora
  }
} catch {
  $det = $_.Exception.Message
  if ($_.Exception.Response) { try { $det += ' ' + (New-Object IO.StreamReader($_.Exception.Response.GetResponseStream())).ReadToEnd() } catch {} }
  Write-Error "alarme-disco: falha na API do GitLab ($det); tento de novo na próxima rodada"
  exit 1
}
$idOut = if ($iid) { $iid } else { '-' }
Set-Content -Path $Estado -Value "$nivel $idOut $ultimo" -Encoding ascii
"alarme-disco: $Maquina ${Unidade}: $pct% nivel=$nivel issue=$idOut"
