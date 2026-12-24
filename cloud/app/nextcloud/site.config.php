<?php
// The image applies these settings only while it installs Nextcloud. This file
// reads them on every request, so a changed domain, address or password takes
// effect after a new deploy.
$trustedDomains = getenv('NEXTCLOUD_TRUSTED_DOMAINS');
if ($trustedDomains) {
  $CONFIG['trusted_domains'] = array_values(array_filter(explode(' ', $trustedDomains)));
}
foreach (['dbhost' => 'POSTGRES_HOST', 'dbpassword' => 'POSTGRES_PASSWORD'] as $setting => $variable) {
  if (getenv($variable)) {
    $CONFIG[$setting] = getenv($variable);
  }
}
