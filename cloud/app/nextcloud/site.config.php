<?php
// The image itself applies NEXTCLOUD_TRUSTED_DOMAINS only while installing.
// This file reads it on every request, so a changed DOMAIN takes effect after
// a new deploy.
$trustedDomains = getenv('NEXTCLOUD_TRUSTED_DOMAINS');
if ($trustedDomains) {
  $CONFIG['trusted_domains'] = array_values(array_filter(explode(' ', $trustedDomains)));
}
