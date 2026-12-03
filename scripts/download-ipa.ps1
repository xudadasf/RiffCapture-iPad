# Download one successful build and verify its committed app version and hash.
param(
    [Parameter(Mandatory)][long]$RunId,
    [string]$Repository = 'xudadasf/RiffCapture-iPad',
    [string]$ExpectedRef = 'HEAD'
)
$ErrorActionPreference = 'Stop'
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$expectedSha = (git -C $repoRoot rev-parse --verify "$ExpectedRef^{commit}").Trim()
if ($LASTEXITCODE -ne 0) { throw '无法解析预期提交。' }
$runJson = gh run view $RunId --repo $Repository --json status,conclusion,headSha,workflowName
if ($LASTEXITCODE -ne 0) { throw '无法读取 GitHub 构建；请检查 gh 登录状态。' }
$run = $runJson | ConvertFrom-Json
if ($run.status -ne 'completed' -or $run.conclusion -ne 'success' -or
    $run.headSha -ne $expectedSha -or $run.workflowName -ne 'RiffCapture iOS') {
    throw '构建未成功、工作流不符或提交不匹配；未下载。'
}
$outDir = Join-Path $repoRoot "output/build-$RunId-$($expectedSha.Substring(0,7))"
if (Test-Path -LiteralPath $outDir) { throw "目录已存在，请先核对已有文件：$outDir" }
gh run download $RunId --repo $Repository --name RiffCapture-unsigned-arm64 --dir $outDir
if ($LASTEXITCODE -ne 0) { throw 'IPA 下载失败。' }
$ipa = Join-Path $outDir 'RiffCapture-unsigned-arm64.ipa'
python (Join-Path $PSScriptRoot 'verify-ipa.py') $ipa --ref $ExpectedRef
if ($LASTEXITCODE -ne 0) { throw '包校验失败；不要安装。' }
Write-Host "已下载并验证：$ipa"
