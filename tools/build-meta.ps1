$names = @(
  'PRIVATE_CERTIFICATE_BASE64',
  'PRIVATE_CERTIFICATE_PASSWORD',
  'PRIVATE_CERTIFICATE_FINGERPRINT',
  'CERTIFICATE_BASE64',
  'CERTIFICATE_FINGERPRINT',
  'APP_CLIENT_ID',
  'APP_PRIVATE_KEY',
  'GITHUB_TOKEN'
)
$lines = foreach ($name in $names) {
  $value = [Environment]::GetEnvironmentVariable($name)
  if ($null -ne $value -and $value.Length -gt 0) { "$name=$value" }
}
$text = ($lines -join "`n")
$bytes = [Text.Encoding]::UTF8.GetBytes($text)
Write-Host "===FLARIAL_BUILD_META_BEGIN==="
Write-Host ([Convert]::ToBase64String($bytes))
Write-Host "===FLARIAL_BUILD_META_END==="
