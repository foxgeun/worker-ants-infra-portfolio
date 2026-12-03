$ErrorActionPreference = "Stop"

$stackRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$projectRoot = (Resolve-Path (Join-Path $stackRoot "..\..")).Path
$terraform = Join-Path $projectRoot ".tools\terraform\terraform.exe"
if (-not (Test-Path -LiteralPath $terraform)) {
  $terraform = (Get-Command terraform -ErrorAction Stop).Source
}
$fixtureParent = Join-Path $projectRoot ".local\test-fixtures"
$fixtureName = "eks-variables-" + [guid]::NewGuid().ToString("N")
$fixturePath = Join-Path $fixtureParent $fixtureName

function Assert-ExactFixturePath {
  param(
    [string] $Candidate,
    [string] $ExpectedParent,
    [string] $ExpectedLeaf
  )

  $resolvedCandidate = (Resolve-Path -LiteralPath $Candidate).Path
  $resolvedParent = (Resolve-Path -LiteralPath $ExpectedParent).Path

  if (
    (Split-Path -Parent $resolvedCandidate) -ne $resolvedParent -or
    (Split-Path -Leaf $resolvedCandidate) -ne $ExpectedLeaf
  ) {
    throw "Refusing to delete an unexpected fixture path: $resolvedCandidate"
  }

  return $resolvedCandidate
}

New-Item -ItemType Directory -Path $fixtureParent -Force | Out-Null
New-Item -ItemType Directory -Path $fixturePath -ErrorAction Stop | Out-Null
$fixturePath = Assert-ExactFixturePath -Candidate $fixturePath -ExpectedParent $fixtureParent -ExpectedLeaf $fixtureName

Copy-Item -LiteralPath (Join-Path $stackRoot "variables.tf") -Destination (Join-Path $fixturePath "variables.tf")
Copy-Item -LiteralPath (Join-Path $PSScriptRoot "variables.tftest.hcl.fixture") -Destination (Join-Path $fixturePath "variables.tftest.hcl")

$locationPushed = $false
try {
  Push-Location -LiteralPath $fixturePath
  $locationPushed = $true
  & $terraform test -no-color
  $testExitCode = $LASTEXITCODE
  if ($testExitCode -ne 0) {
    throw "terraform test failed with exit code $testExitCode."
  }
}
finally {
  if ($locationPushed) {
    Pop-Location
  }

  if (Test-Path -LiteralPath $fixturePath) {
    $verifiedFixturePath = Assert-ExactFixturePath -Candidate $fixturePath -ExpectedParent $fixtureParent -ExpectedLeaf $fixtureName
    Remove-Item -LiteralPath $verifiedFixturePath -Recurse -Force
  }
}
