$ErrorActionPreference = "Stop"

$bootstrapUrl = "https://gist.githubusercontent.com/feistiny/f1e014382550056e77f134f097ba60d2/raw/bootstrap-windows.ps1"
Invoke-RestMethod -Uri $bootstrapUrl | Invoke-Expression
