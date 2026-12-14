<#
instalar.ps1 (VirtualDockerLab) - Compatibility forwarder. Version 1.0.0 called the installer "instalar.ps1", and its
updater (the panel's U key) runs that name right after downloading a new version. This file lets that update
finish: it runs install.ps1 with the equivalent options. It will be removed in a later version.

Use install.ps1 instead.
#>
param([switch]$SinPrueba, [switch]$CerrarPanel)
$forward = @{}
if ($SinPrueba)   { $forward.SkipTest = $true }
if ($CerrarPanel) { $forward.ClosePanel = $true }
& (Join-Path $PSScriptRoot 'install.ps1') @forward
