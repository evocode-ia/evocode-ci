# Limpeza automática do runner shell do GitLab no Windows (win-evo-build-01).
# Roda todo dia pela tarefa agendada "GitLab Runner - limpeza" (SYSTEM). Apaga:
#   1. checkouts em BuildsDir sem job há DiasSemUso dias (o job faz fetch, que atualiza .git\FETCH_HEAD);
#   2. arquivos de CacheDir sem uso há DiasCache dias;
#   3. se o disco ainda tiver menos de LivreMinGB livres, os checkouts mais antigos, um a um,
#      poupando o que teve job nas últimas 3 horas (pode estar rodando agora).
# Não mexe em nada fora de BuildsDir e CacheDir.
param(
  [string]$BuildsDir = 'C:\gl\b',
  [string]$CacheDir = 'C:\gl\c',
  [int]$DiasSemUso = 7,
  [int]$DiasCache = 14,
  [int]$LivreMinGB = 20,
  [string]$Log = 'C:\GitLab-Runner\limpeza.log'
)
$ErrorActionPreference = 'Continue'

function Registra([string]$m) { "{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $m | Add-Content -Path $Log -Encoding utf8 }
function LivreGB { [math]::Round((Get-PSDrive ($BuildsDir.Substring(0, 1))).Free / 1GB, 1) }
function UltimoUso([string]$dir) {
  $marcas = '.git\FETCH_HEAD', '.git\index', '.git\HEAD' | ForEach-Object { Join-Path $dir $_ } | Where-Object { Test-Path $_ }
  if (-not $marcas) { return (Get-Item $dir).LastWriteTime }
  ($marcas | ForEach-Object { (Get-Item $_ -Force).LastWriteTime } | Measure-Object -Maximum).Maximum
}
function Apaga([string]$dir, [string]$motivo) {
  # cmd rmdir lida com caminho longo e arquivo somente leitura do git melhor que Remove-Item.
  cmd /c "rmdir /s /q `"\\?\$dir`"" 2>$null
  if (Test-Path $dir) { Registra "FALHOU ao apagar $dir ($motivo)" } else { Registra "apagado $dir ($motivo)" }
}

Registra "inicio: livre $(LivreGB) GB"
$checkouts = @()
if (Test-Path $BuildsDir) {
  $checkouts = Get-ChildItem $BuildsDir -Directory -Recurse -Depth 6 -Force -ErrorAction SilentlyContinue |
    Where-Object { Test-Path (Join-Path $_.FullName '.git') } |
    ForEach-Object { [pscustomobject]@{ Dir = $_.FullName; Uso = UltimoUso $_.FullName } }
}
$limite = (Get-Date).AddDays(-$DiasSemUso)
foreach ($c in $checkouts | Where-Object { $_.Uso -lt $limite }) { Apaga $c.Dir "sem job desde $($c.Uso.ToString('yyyy-MM-dd'))" }

if (Test-Path $CacheDir) {
  $velhos = Get-ChildItem $CacheDir -File -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-$DiasCache) }
  $n = ($velhos | Measure-Object).Count
  $velhos | Remove-Item -Force -ErrorAction SilentlyContinue
  if ($n) { Registra "cache: $n arquivo(s) com mais de $DiasCache dias" }
}

if ((LivreGB) -lt $LivreMinGB) {
  $recente = (Get-Date).AddHours(-3)
  $restantes = $checkouts | Where-Object { (Test-Path $_.Dir) -and $_.Uso -lt $recente } | Sort-Object Uso
  foreach ($c in $restantes) {
    if ((LivreGB) -ge $LivreMinGB) { break }
    Apaga $c.Dir "disco abaixo de $LivreMinGB GB livres"
  }
}
Registra "fim: livre $(LivreGB) GB"
# Log com as últimas 1000 linhas.
$linhas = Get-Content $Log -ErrorAction SilentlyContinue
if ($linhas.Count -gt 1000) { $linhas | Select-Object -Last 1000 | Set-Content $Log -Encoding utf8 }
